-- 014_kyc_support_settings_security.sql | Run AFTER 013. Safe to re-run. Deletes nothing and keeps all existing records.
-- Adds: new identity-document types, customer support tickets, notification preferences, and database-level
-- enforcement of two-step verification (TOTP) for staff accounts that have it switched on.

-- Safety check: stops with a clear message if an earlier migration has not been applied.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('014');

select public.hc_require_migration('014');

-- ===== 1. Two-step verification helpers =====
-- A member WITHOUT two-step verification is unaffected. A member WITH a verified authenticator only counts as
-- fully signed in once their session has passed the code check (assurance level "aal2").
create or replace function public.mfa_ok() returns boolean language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status = 'verified')
              then coalesce(auth.jwt() ->> 'aal','aal1') = 'aal2' else true end $$;
revoke all on function public.mfa_ok() from public, anon, authenticated;

-- Staff powers now also require the code check for any staff account that has two-step verification on.
create or replace function public.is_staff(p_roles text[]) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and status = 'active' and role::text = any(p_roles)) and public.mfa_ok() $$;
revoke all on function public.is_staff(text[]) from public, anon;
grant execute on function public.is_staff(text[]) to authenticated;

-- ===== 2. Identity verification: four ID types (older records keep their original type) =====
alter table public.kyc_submissions drop constraint if exists kyc_submissions_id_type_check;
alter table public.kyc_submissions add constraint kyc_submissions_id_type_check
  check (id_type in ('national_id','passport','drivers_license','other_gov_id','nin','voters_card'));

create or replace function public.submit_kyc(p_name text, p_type text, p_last4 text, p_doc text, p_selfie text) returns public.kyc_submissions
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); s public.kyc_submissions;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not public.mfa_ok() then raise exception 'mfa_required'; end if;
  if length(trim(coalesce(p_name,''))) < 3 or p_type not in ('national_id','passport','drivers_license','other_gov_id')
     or coalesce(p_last4,'') !~ '^[0-9A-Za-z]{4}$' or coalesce(p_doc,'') not like uid::text||'/%' or coalesce(p_selfie,'') not like uid::text||'/%'
     or p_doc like '%..%' or p_selfie like '%..%' then raise exception 'invalid_kyc'; end if;
  begin insert into public.kyc_submissions(user_id,legal_name,id_type,id_last4,document_path,selfie_path) values (uid,trim(p_name),p_type,p_last4,p_doc,p_selfie) returning * into s;
  exception when unique_violation then raise exception 'already_submitted'; end;
  update public.profiles set kyc_status = 'pending' where id = uid;
  return s;
end $$;
revoke all on function public.submit_kyc(text,text,text,text,text) from public, anon; grant execute on function public.submit_kyc(text,text,text,text,text) to authenticated;

-- ===== 3. Notification preferences (security alerts can never be switched off) =====
create table if not exists public.notification_preferences (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  n_reward boolean not null default true, n_referral boolean not null default true, n_payment boolean not null default true,
  n_withdrawal boolean not null default true, n_membership boolean not null default true, n_mining boolean not null default true,
  n_system boolean not null default true, updated_at timestamptz not null default now());
alter table public.notification_preferences enable row level security;
drop policy if exists np_own on public.notification_preferences; create policy np_own on public.notification_preferences for select to authenticated using (user_id = auth.uid());
revoke all on public.notification_preferences from anon, authenticated; grant select on public.notification_preferences to authenticated;

create or replace function public.save_notification_prefs(p_prefs jsonb) returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  insert into public.notification_preferences(user_id,n_reward,n_referral,n_payment,n_withdrawal,n_membership,n_mining,n_system) values (uid,
    coalesce((p_prefs->>'reward')::boolean,true), coalesce((p_prefs->>'referral')::boolean,true), coalesce((p_prefs->>'payment')::boolean,true),
    coalesce((p_prefs->>'withdrawal')::boolean,true), coalesce((p_prefs->>'membership')::boolean,true), coalesce((p_prefs->>'mining')::boolean,true), coalesce((p_prefs->>'system')::boolean,true))
  on conflict (user_id) do update set n_reward = excluded.n_reward, n_referral = excluded.n_referral, n_payment = excluded.n_payment, n_withdrawal = excluded.n_withdrawal,
    n_membership = excluded.n_membership, n_mining = excluded.n_mining, n_system = excluded.n_system, updated_at = now();
end $$;
revoke all on function public.save_notification_prefs(jsonb) from public, anon; grant execute on function public.save_notification_prefs(jsonb) to authenticated;

create or replace function public._notify(p_uid uuid, p_kind text, p_title text, p_body text) returns void language plpgsql security definer set search_path = public as $$
declare ok boolean := true;
begin
  if p_kind <> 'security' then
    select case p_kind when 'reward' then n_reward when 'referral' then n_referral when 'payment' then n_payment when 'withdrawal' then n_withdrawal
                       when 'membership' then n_membership when 'mining' then n_mining when 'system' then n_system else true end
      into ok from public.notification_preferences where user_id = p_uid;
    if not found then ok := true; end if;     -- no saved choices yet: everything is on
  end if;
  if coalesce(ok,true) then insert into public.notifications(user_id,kind,title,body) values (p_uid,p_kind,p_title,p_body); end if;
end $$;
revoke all on function public._notify(uuid,text,text,text) from public, anon, authenticated;

-- ===== 4. Customer support =====
create table if not exists public.support_tickets (
  id uuid primary key default gen_random_uuid(), reference text not null unique,
  user_id uuid not null references public.profiles(id) on delete cascade,
  subject text not null check (char_length(subject) between 3 and 120),
  category text not null check (category in ('account','payments','withdrawals','membership','mining_rewards','identity','technical','other')),
  status text not null default 'open' check (status in ('open','in_progress','awaiting_member','resolved','closed')),
  assigned_to uuid references public.profiles(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now(), resolved_at timestamptz);
create index if not exists support_tickets_user_idx on public.support_tickets(user_id, updated_at desc);
create index if not exists support_tickets_status_idx on public.support_tickets(status, updated_at desc);
create table if not exists public.support_messages (
  id bigint generated always as identity primary key, ticket_id uuid not null references public.support_tickets(id) on delete cascade,
  author_id uuid not null references public.profiles(id), author_type text not null check (author_type in ('member','staff')),
  body text not null check (char_length(body) between 1 and 4000), attachment_path text, is_internal boolean not null default false, created_at timestamptz not null default now());
create index if not exists support_messages_ticket_idx on public.support_messages(ticket_id, created_at);
drop trigger if exists support_tickets_touch on public.support_tickets;
create trigger support_tickets_touch before update on public.support_tickets for each row execute function public.set_updated_at();

alter table public.support_tickets enable row level security; alter table public.support_messages enable row level security;
drop policy if exists tk_own on public.support_tickets; create policy tk_own on public.support_tickets for select to authenticated using (user_id = auth.uid());
drop policy if exists msg_own on public.support_messages; create policy msg_own on public.support_messages for select to authenticated
  using (not is_internal and exists (select 1 from public.support_tickets t where t.id = ticket_id and t.user_id = auth.uid()));
drop policy if exists staff_read on public.support_tickets; create policy staff_read on public.support_tickets for select to authenticated using (public.is_staff(array['support','admin','super_admin']));
drop policy if exists staff_read on public.support_messages; create policy staff_read on public.support_messages for select to authenticated using (public.is_staff(array['support','admin','super_admin']));
revoke all on public.support_tickets, public.support_messages from anon, authenticated; grant select on public.support_tickets, public.support_messages to authenticated;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values ('support','support',false,5242880,array['image/jpeg','image/png','application/pdf']) on conflict (id) do nothing;
drop policy if exists support_obj_insert on storage.objects;
create policy support_obj_insert on storage.objects for insert to authenticated with check (bucket_id = 'support' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists support_obj_read on storage.objects;
create policy support_obj_read on storage.objects for select to authenticated using (bucket_id = 'support' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_staff(array['support','admin','super_admin'])));

create or replace function public.create_support_ticket(p_subject text, p_category text, p_message text, p_attachment text default null) returns public.support_tickets
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); t public.support_tickets; ref text;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if char_length(trim(coalesce(p_subject,''))) < 3 or char_length(trim(coalesce(p_subject,''))) > 120 or char_length(trim(coalesce(p_message,''))) < 5 or char_length(coalesce(p_message,'')) > 4000
     or p_category not in ('account','payments','withdrawals','membership','mining_rewards','identity','technical','other') then raise exception 'invalid_ticket'; end if;
  if p_attachment is not null and (p_attachment not like uid::text||'/%' or p_attachment like '%..%') then raise exception 'invalid_attachment'; end if;
  if (select count(*) from public.support_tickets where user_id = uid and created_at > now() - interval '24 hours') >= 10 then raise exception 'too_many_tickets'; end if;
  loop ref := 'HC-T-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,8)); exit when not exists (select 1 from public.support_tickets where reference = ref); end loop;
  insert into public.support_tickets(reference,user_id,subject,category) values (ref,uid,trim(p_subject),p_category) returning * into t;
  insert into public.support_messages(ticket_id,author_id,author_type,body,attachment_path) values (t.id,uid,'member',trim(p_message),p_attachment);
  perform public._notify(uid,'system','Support request received','Ticket '||ref||' is open. Replies will appear in your support requests.');
  return t;
end $$;
create or replace function public.add_support_message(p_ticket uuid, p_message text, p_attachment text default null) returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); t public.support_tickets;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select * into t from public.support_tickets where id = p_ticket and user_id = uid for update;
  if not found then raise exception 'not_found'; end if;
  if t.status = 'closed' then raise exception 'ticket_closed'; end if;
  if char_length(trim(coalesce(p_message,''))) < 1 or char_length(coalesce(p_message,'')) > 4000 then raise exception 'invalid_message'; end if;
  if p_attachment is not null and (p_attachment not like uid::text||'/%' or p_attachment like '%..%') then raise exception 'invalid_attachment'; end if;
  if (select count(*) from public.support_messages where author_id = uid and created_at > now() - interval '1 hour') >= 30 then raise exception 'too_many_messages'; end if;
  insert into public.support_messages(ticket_id,author_id,author_type,body,attachment_path) values (p_ticket,uid,'member',trim(p_message),p_attachment);
  update public.support_tickets set status = case when status in ('resolved','awaiting_member') then 'open' else status end,
    resolved_at = case when status = 'resolved' then null else resolved_at end where id = p_ticket;
end $$;
create or replace function public.admin_support_reply(p_ticket uuid, p_message text, p_internal boolean default false, p_status text default null) returns void
language plpgsql security definer set search_path = public as $$
declare t public.support_tickets; ns text;
begin
  if not public.is_staff(array['support','admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into t from public.support_tickets where id = p_ticket for update;
  if not found then raise exception 'not_found'; end if;
  if char_length(trim(coalesce(p_message,''))) < 1 or char_length(p_message) > 4000 then raise exception 'invalid_message'; end if;
  if p_status is not null and p_status not in ('open','in_progress','awaiting_member','resolved','closed') then raise exception 'bad_status'; end if;
  insert into public.support_messages(ticket_id,author_id,author_type,body,is_internal) values (p_ticket,auth.uid(),'staff',trim(p_message),coalesce(p_internal,false));
  ns := coalesce(p_status, case when coalesce(p_internal,false) then t.status when t.status in ('open','in_progress') then 'awaiting_member' else t.status end);
  update public.support_tickets set status = ns, resolved_at = case when ns = 'resolved' then now() else resolved_at end where id = p_ticket;
  if not coalesce(p_internal,false) then perform public._notify(t.user_id,'system','New reply on '||t.reference,left(trim(p_message),140)); end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'SUPPORT_REPLY','support_tickets',p_ticket::text,jsonb_build_object('internal',coalesce(p_internal,false),'status',ns));
end $$;
create or replace function public.admin_set_ticket_status(p_ticket uuid, p_status text) returns void language plpgsql security definer set search_path = public as $$
declare t public.support_tickets;
begin
  if not public.is_staff(array['support','admin','super_admin']) then raise exception 'not_authorized'; end if;
  if p_status not in ('open','in_progress','awaiting_member','resolved','closed') then raise exception 'bad_status'; end if;
  update public.support_tickets set status = p_status, resolved_at = case when p_status = 'resolved' then now() else resolved_at end where id = p_ticket returning * into t;
  if not found then raise exception 'not_found'; end if;
  if p_status in ('resolved','closed') then perform public._notify(t.user_id,'system','Support request '||p_status,'Ticket '||t.reference||' is now '||p_status||'. Reply on the ticket if you still need help.'); end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'SUPPORT_STATUS','support_tickets',p_ticket::text,jsonb_build_object('status',p_status));
end $$;
revoke all on function public.create_support_ticket(text,text,text,text), public.add_support_message(uuid,text,text), public.admin_support_reply(uuid,text,boolean,text), public.admin_set_ticket_status(uuid,text) from public, anon;
grant execute on function public.create_support_ticket(text,text,text,text), public.add_support_message(uuid,text,text), public.admin_support_reply(uuid,text,boolean,text), public.admin_set_ticket_status(uuid,text) to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('014','014_kyc_support_settings_security.sql');
