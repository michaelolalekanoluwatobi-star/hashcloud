-- 011_admin_kyc_notifications.sql | Run AFTER 010. Safe to re-run. Does not delete data.
-- Adds: NGN membership prices, notifications, KYC (private storage + manual review), admin permissions and controlled money actions.
-- Admin roles (set in profiles.role): support, finance, admin, super_admin.

-- ===== 1. Your approved NGN prices (kobo). Free Cloud needs no price. Payments stay OFF until you enable them. =====
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('011');

insert into public.membership_plan_prices(plan_id,currency,amount_minor) values
 (2,'NGN',700000),(3,'NGN',2100000),(4,'NGN',4200000),(5,'NGN',8400000),(6,'NGN',14000000)
on conflict (plan_id,currency) do nothing;

-- ===== 2. Notifications =====
create table if not exists public.notifications (
  id bigint generated always as identity primary key, user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('reward','referral','payment','withdrawal','membership','security','system','mining')),
  title text not null, body text, is_read boolean not null default false, created_at timestamptz not null default now());
create index if not exists notifications_user_idx on public.notifications(user_id, created_at desc);
alter table public.notifications enable row level security;
drop policy if exists notif_own on public.notifications; create policy notif_own on public.notifications for select to authenticated using (user_id = auth.uid());
revoke all on public.notifications from anon, authenticated; grant select on public.notifications to authenticated;
create or replace function public.mark_notifications_read() returns void language sql security definer set search_path = public as $$
  update public.notifications set is_read = true where user_id = auth.uid() and not is_read $$;
revoke all on function public.mark_notifications_read() from public, anon; grant execute on function public.mark_notifications_read() to authenticated;
create or replace function public._notify(p_uid uuid, p_kind text, p_title text, p_body text) returns void language sql security definer set search_path = public as $$
  insert into public.notifications(user_id,kind,title,body) values (p_uid,p_kind,p_title,p_body) $$;
revoke all on function public._notify(uuid,text,text,text) from public, anon, authenticated;

create or replace function public.trg_notify_ledger() returns trigger language plpgsql security definer set search_path = public as $$
begin perform public._notify(new.user_id, case new.kind when 'mining' then 'mining' when 'referral' then 'referral' else 'reward' end,
  '+'||trim(to_char(round(new.amount,4),'FM999999990.0099'))||' HSC credited', coalesce(new.note,new.kind)); return new; end $$;
create or replace function public.trg_notify_withdrawal() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then perform public._notify(new.user_id,'withdrawal','Withdrawal requested','$'||new.amount||' to '||new.bank_name||'. Reference '||new.reference);
  elsif old.status <> new.status then perform public._notify(new.user_id,'withdrawal','Withdrawal '||replace(new.status,'_',' '),'Reference '||new.reference||coalesce('. Reason: '||new.failure_reason,'')); end if;
  return new; end $$;
create or replace function public.trg_notify_payment() returns trigger language plpgsql security definer set search_path = public as $$
begin if old.status <> 'success' and new.status = 'success' then perform public._notify(new.user_id,'membership','Membership activated','Payment '||new.reference||' confirmed. Your new Cloud is active.'); end if; return new; end $$;
create or replace function public.trg_notify_submission() returns trigger language plpgsql security definer set search_path = public as $$
begin if old.status <> new.status then perform public._notify(new.user_id,'reward','Task '||replace(new.status,'_',' '),coalesce('Reason: '||new.reject_reason,'Your submission was approved.')); end if; return new; end $$;
drop trigger if exists notify_ledger on public.hashcoin_ledger; create trigger notify_ledger after insert on public.hashcoin_ledger for each row execute function public.trg_notify_ledger();
drop trigger if exists notify_withdrawal on public.withdrawals; create trigger notify_withdrawal after insert or update on public.withdrawals for each row execute function public.trg_notify_withdrawal();
drop trigger if exists notify_payment on public.payments; create trigger notify_payment after update on public.payments for each row execute function public.trg_notify_payment();
drop trigger if exists notify_submission on public.task_submissions; create trigger notify_submission after update on public.task_submissions for each row execute function public.trg_notify_submission();

-- ===== 3. KYC: private documents, manual review now, provider can be connected later =====
create table if not exists public.kyc_submissions (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references public.profiles(id) on delete cascade,
  legal_name text not null, id_type text not null check (id_type in ('nin','passport','drivers_license','voters_card')),
  id_last4 text not null check (id_last4 ~ '^[0-9A-Za-z]{4}$'), document_path text not null, selfie_path text not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')), reject_reason text,
  provider text, provider_reference text, reviewed_by uuid references public.profiles(id), reviewed_at timestamptz, created_at timestamptz not null default now());
create unique index if not exists one_open_kyc on public.kyc_submissions(user_id) where status in ('pending','approved');
alter table public.kyc_submissions enable row level security;
drop policy if exists kyc_own on public.kyc_submissions; create policy kyc_own on public.kyc_submissions for select to authenticated using (user_id = auth.uid());
revoke all on public.kyc_submissions from anon, authenticated; grant select on public.kyc_submissions to authenticated;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values ('kyc','kyc',false,5242880,array['image/jpeg','image/png','application/pdf']) on conflict (id) do nothing;
drop policy if exists kyc_obj_insert on storage.objects;
create policy kyc_obj_insert on storage.objects for insert to authenticated with check (bucket_id='kyc' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists kyc_obj_read on storage.objects;
create policy kyc_obj_read on storage.objects for select to authenticated using (bucket_id='kyc' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_staff(array['admin','super_admin'])));

create or replace function public.submit_kyc(p_name text, p_type text, p_last4 text, p_doc text, p_selfie text) returns public.kyc_submissions
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); s public.kyc_submissions;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if length(trim(coalesce(p_name,''))) < 3 or p_type not in ('nin','passport','drivers_license','voters_card') or coalesce(p_last4,'') !~ '^[0-9A-Za-z]{4}$'
     or coalesce(p_doc,'') not like uid::text||'/%' or coalesce(p_selfie,'') not like uid::text||'/%' then raise exception 'invalid_kyc'; end if;
  begin insert into public.kyc_submissions(user_id,legal_name,id_type,id_last4,document_path,selfie_path) values (uid,trim(p_name),p_type,p_last4,p_doc,p_selfie) returning * into s;
  exception when unique_violation then raise exception 'already_submitted'; end;
  update public.profiles set kyc_status='pending' where id=uid;
  return s;
end $$;
create or replace function public.admin_pending_kyc() returns table(id uuid, user_id uuid, name text, email text, legal_name text, id_type text, id_last4 text, document_path text, selfie_path text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  return query select k.id,k.user_id,p.full_name,p.email,k.legal_name,k.id_type,k.id_last4,k.document_path,k.selfie_path,k.created_at
    from public.kyc_submissions k join public.profiles p on p.id=k.user_id where k.status='pending' order by k.created_at;
end $$;
create or replace function public.admin_review_kyc(p_id uuid, p_approve boolean, p_reason text) returns void language plpgsql security definer set search_path = public as $$
declare k public.kyc_submissions;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into k from public.kyc_submissions where id=p_id and status='pending' for update;
  if not found then raise exception 'not_found'; end if;
  if p_approve then
    update public.kyc_submissions set status='approved', reviewed_by=auth.uid(), reviewed_at=now() where id=p_id;
    update public.profiles set kyc_status='verified' where id=k.user_id;
    perform public._notify(k.user_id,'security','Identity verified','You can now request withdrawals.');
  else
    if coalesce(trim(p_reason),'')='' then raise exception 'reason_required'; end if;
    update public.kyc_submissions set status='rejected', reject_reason=trim(p_reason), reviewed_by=auth.uid(), reviewed_at=now() where id=p_id;
    update public.profiles set kyc_status='rejected' where id=k.user_id;
    perform public._notify(k.user_id,'security','Identity verification rejected','Reason: '||trim(p_reason)||'. You can submit again.');
  end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),case when p_approve then 'APPROVE_KYC' else 'REJECT_KYC' end,'kyc_submissions',p_id::text,jsonb_build_object('user_id',k.user_id,'reason',p_reason));
end $$;

-- ===== 4. Withdrawals: admins review, approve or reject. They can NEVER mark a withdrawal Paid. =====
create or replace function public.admin_withdrawal_action(p_id uuid, p_action text, p_note text) returns public.withdrawals
language plpgsql security definer set search_path = public as $$
declare w public.withdrawals;
begin
  if not public.is_staff(array['finance','admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into w from public.withdrawals where id=p_id for update;
  if not found then raise exception 'not_found'; end if;
  if p_action = 'review' and w.status = 'pending' then update public.withdrawals set status='under_review' where id=p_id;
  elsif p_action = 'approve' and w.status = 'under_review' then update public.withdrawals set status='approved' where id=p_id;
  elsif p_action = 'reject' and w.status in ('pending','under_review','approved') then
    if coalesce(trim(p_note),'')='' then raise exception 'reason_required'; end if;
    update public.withdrawals set status='rejected', failure_reason=trim(p_note) where id=p_id;
    insert into public.cash_ledger(user_id,account,amount,source,withdrawal_id,reference,note) values
      (w.user_id,'held',-w.amount,'withdrawal',w.id,'wd:'||w.id||':rel_h','Withdrawal rejected: hold released'),
      (w.user_id,'available',w.amount,'withdrawal',w.id,'wd:'||w.id||':rel_a','Withdrawal rejected: hold released');
  else raise exception 'invalid_transition'; end if;
  update public.withdrawals set reviewed_by=auth.uid(), reviewed_at=now(), updated_at=now() where id=p_id returning * into w;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'WITHDRAWAL_'||upper(p_action),'withdrawals',p_id::text,jsonb_build_object('note',p_note));
  return w;
end $$;
-- Only trusted payout code (service role) can mark a withdrawal Processing or Paid, after the provider confirms.
create or replace function public.mark_withdrawal_processing(p_id uuid, p_provider_ref text) returns void language sql security definer set search_path = public as $$
  update public.withdrawals set status='processing', provider_reference=p_provider_ref, updated_at=now() where id=p_id and status='approved' $$;
create or replace function public.settle_withdrawal(p_reference text, p_provider_ref text, p_settled_amount numeric, p_settled_rate numeric) returns text
language plpgsql security definer set search_path = public as $$
declare w public.withdrawals;
begin
  select * into w from public.withdrawals where reference=p_reference for update;
  if not found then return 'unknown_reference'; end if;
  if w.status = 'paid' then return 'already_settled'; end if;
  if w.status not in ('approved','processing') then return 'invalid_state'; end if;
  update public.withdrawals set status='paid', provider_reference=coalesce(p_provider_ref,provider_reference), settled_amount=p_settled_amount, settled_rate=p_settled_rate, completed_at=now(), updated_at=now() where id=w.id;
  insert into public.cash_ledger(user_id,account,amount,source,withdrawal_id,reference,note) values
    (w.user_id,'held',-w.amount,'withdrawal',w.id,'wd:'||w.id||':paid_h','Withdrawal paid'),(w.user_id,'paid',w.amount,'withdrawal',w.id,'wd:'||w.id||':paid_p','Withdrawal paid');
  return 'paid';
end $$;
revoke all on function public.mark_withdrawal_processing(uuid,text), public.settle_withdrawal(text,text,numeric,numeric) from public, anon, authenticated;
grant execute on function public.mark_withdrawal_processing(uuid,text), public.settle_withdrawal(text,text,numeric,numeric) to service_role;

-- ===== 5. Prize pools: funding changes only through a logged, verified action =====
create table if not exists public.pool_funding_log (id bigint generated always as identity primary key, pool_id uuid not null references public.funding_pools(id), amount_usd numeric(14,2) not null check (amount_usd > 0), note text not null, created_by uuid references public.profiles(id), created_at timestamptz not null default now());
drop trigger if exists pool_log_no_change on public.pool_funding_log; create trigger pool_log_no_change before update or delete on public.pool_funding_log for each row execute function public.block_ledger_changes();
alter table public.pool_funding_log enable row level security; revoke all on public.pool_funding_log from anon, authenticated;
create or replace function public.admin_create_pool(p_name text, p_source text) returns uuid language plpgsql security definer set search_path = public as $$
declare i uuid;
begin
  if not public.is_staff(array['finance','admin','super_admin']) then raise exception 'not_authorized'; end if;
  insert into public.funding_pools(name,source) values (trim(p_name),p_source) returning id into i;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'CREATE_POOL','funding_pools',i::text,jsonb_build_object('name',p_name,'source',p_source)); return i;
end $$;
create or replace function public.admin_fund_pool(p_pool uuid, p_amount numeric, p_note text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['finance','admin','super_admin']) then raise exception 'not_authorized'; end if;
  if p_amount is null or p_amount <= 0 or coalesce(trim(p_note),'')='' then raise exception 'amount_and_note_required'; end if;
  update public.funding_pools set funded_usd = funded_usd + round(p_amount,2) where id=p_pool and status='active';
  if not found then raise exception 'not_found'; end if;
  insert into public.pool_funding_log(pool_id,amount_usd,note,created_by) values (p_pool,round(p_amount,2),trim(p_note),auth.uid());
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'FUND_POOL','funding_pools',p_pool::text,jsonb_build_object('amount',p_amount,'note',p_note));
end $$;

-- ===== 6. Admin overview, broadcast and role control =====
create or replace function public.admin_overview() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  return jsonb_build_object(
    'users',(select count(*) from public.profiles),'new_7d',(select count(*) from public.profiles where created_at > now()-interval '7 days'),
    'active_sessions',(select count(*) from public.mining_sessions where status='active'),
    'hsc_credited',(select coalesce(sum(amount),0) from public.hashcoin_ledger where amount > 0),
    'pending_submissions',(select count(*) from public.task_submissions where status='pending_review'),
    'open_flags',(select count(*) from public.fraud_flags where status='open'),'pending_kyc',(select count(*) from public.kyc_submissions where status='pending'),
    'open_withdrawals',(select count(*) from public.withdrawals where status in ('pending','under_review','approved','processing')),
    'paid_memberships',(select count(*) from public.payments where status='success'),
    'ngn_received',(select coalesce(sum(amount_minor),0)/100.0 from public.payments where status='success' and currency='NGN'));
end $$;
create or replace function public.admin_broadcast(p_title text, p_body text) returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if coalesce(trim(p_title),'')='' then raise exception 'title_required'; end if;
  insert into public.notifications(user_id,kind,title,body) select id,'system',trim(p_title),p_body from public.profiles where status='active';
  get diagnostics n = row_count;
  insert into public.audit_logs(actor_id,action,table_name,new_data) values (auth.uid(),'BROADCAST','notifications',jsonb_build_object('title',p_title,'recipients',n)); return n;
end $$;
create or replace function public.admin_set_role(p_user uuid, p_role text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  if p_user = auth.uid() then raise exception 'cannot_change_own_role'; end if;
  update public.profiles set role = p_role::public.app_role where id = p_user;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'SET_ROLE','profiles',p_user::text,jsonb_build_object('role',p_role));
end $$;

-- ===== 7. Staff access (row-level rules; ordinary members still see only their own rows) =====
do $$ declare t text; begin
  foreach t in array array['profiles','mining_sessions','hashcoin_ledger','referral_rewards','task_submissions','prize_awards','memberships','reward_campaigns','competitions','membership_plans','membership_plan_prices','competition_prizes','checkin_state'] loop
    execute format('drop policy if exists staff_read on public.%I', t);
    execute format('create policy staff_read on public.%I for select to authenticated using (public.is_staff(array[''support'',''admin'',''super_admin'']))', t);
  end loop;
  foreach t in array array['payments','withdrawals','cash_ledger','funding_pools','pool_funding_log'] loop
    execute format('drop policy if exists staff_read on public.%I', t);
    execute format('create policy staff_read on public.%I for select to authenticated using (public.is_staff(array[''finance'',''admin'',''super_admin'']))', t);
  end loop;
  foreach t in array array['audit_logs','kyc_submissions'] loop
    execute format('drop policy if exists staff_read on public.%I', t);
    execute format('create policy staff_read on public.%I for select to authenticated using (public.is_staff(array[''admin'',''super_admin'']))', t);
  end loop;
  foreach t in array array['membership_plans','membership_plan_prices','reward_campaigns','reward_settings','referral_config','mining_config','withdrawal_config','payment_config','supported_currencies','competitions','competition_prizes'] loop
    execute format('drop policy if exists staff_ins on public.%I', t);
    execute format('create policy staff_ins on public.%I for insert to authenticated with check (public.is_staff(array[''admin'',''super_admin'']))', t);
    execute format('drop policy if exists staff_upd on public.%I', t);
    execute format('create policy staff_upd on public.%I for update to authenticated using (public.is_staff(array[''admin'',''super_admin''])) with check (public.is_staff(array[''admin'',''super_admin'']))', t);
  end loop;
  foreach t in array array['reward_settings','mining_config','withdrawal_config','referral_config'] loop
    execute format('drop trigger if exists %1$s_touch on public.%1$I', t);
    execute format('create trigger %1$s_touch before update on public.%1$I for each row execute function public.set_updated_at()', t);
  end loop;
end $$;
drop policy if exists staff_del on public.competition_prizes;
create policy staff_del on public.competition_prizes for delete to authenticated using (public.is_staff(array['admin','super_admin']));
grant select on public.audit_logs, public.funding_pools, public.pool_funding_log, public.kyc_submissions to authenticated;
grant insert, update on public.membership_plans, public.membership_plan_prices, public.reward_campaigns, public.competition_prizes, public.supported_currencies to authenticated;
grant update on public.reward_settings, public.referral_config, public.mining_config, public.withdrawal_config, public.payment_config to authenticated;
grant delete on public.competition_prizes to authenticated;
grant insert (title,description,rules,metric,starts_at,ends_at,prize_text,prize_type,prize_hsc_total,prize_cash_total,prize_pool_id,eligibility,entry_conditions,distribution_date,is_published) on public.competitions to authenticated;
grant update (title,description,rules,metric,starts_at,ends_at,prize_text,prize_type,prize_hsc_total,prize_cash_total,prize_pool_id,eligibility,entry_conditions,distribution_date,is_published) on public.competitions to authenticated;

revoke all on function public.submit_kyc(text,text,text,text,text), public.admin_pending_kyc(), public.admin_review_kyc(uuid,boolean,text), public.admin_withdrawal_action(uuid,text,text),
  public.admin_create_pool(text,text), public.admin_fund_pool(uuid,numeric,text), public.admin_overview(), public.admin_broadcast(text,text), public.admin_set_role(uuid,text) from public, anon;
grant execute on function public.submit_kyc(text,text,text,text,text), public.admin_pending_kyc(), public.admin_review_kyc(uuid,boolean,text), public.admin_withdrawal_action(uuid,text,text),
  public.admin_create_pool(text,text), public.admin_fund_pool(uuid,numeric,text), public.admin_overview(), public.admin_broadcast(text,text), public.admin_set_role(uuid,text) to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('011','011_admin_kyc_notifications.sql');
