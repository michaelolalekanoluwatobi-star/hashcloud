-- 011_prices_notifications_kyc_admin.sql | Run AFTER 010. Safe to re-run. Does not delete data.
-- Adds: your NGN prices (permanent memberships), notifications, KYC (manual review), the secure admin functions,
-- and staff-only read access. Payments, withdrawals and mining stay CLOSED until a super admin opens them.

-- ===== 1. Prices: one-time, permanent. Amounts are in kobo (NGN x 100) =====
update public.membership_plans set duration_days = null;
insert into public.membership_plan_prices(plan_id,currency,amount_minor) values
 (2,'NGN',700000),(3,'NGN',2100000),(4,'NGN',4200000),(5,'NGN',8400000),(6,'NGN',14000000)
on conflict (plan_id,currency) do nothing;

-- ===== 2. Notifications =====
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null, title text not null, body text, created_at timestamptz not null default now(), read_at timestamptz);
create index if not exists notifications_user_idx on public.notifications(user_id, created_at desc);
alter table public.notifications enable row level security;
drop policy if exists notif_own on public.notifications; create policy notif_own on public.notifications for select to authenticated using (user_id = auth.uid());
revoke all on public.notifications from anon, authenticated; grant select on public.notifications to authenticated;
create or replace function public._notify(p_uid uuid, p_kind text, p_title text, p_body text) returns void language sql security definer set search_path = public as $$
  insert into public.notifications(user_id,kind,title,body) values (p_uid,p_kind,p_title,p_body) $$;
revoke all on function public._notify(uuid,text,text,text) from public, anon, authenticated;
create or replace function public.mark_notifications_read() returns void language sql security definer set search_path = public as $$
  update public.notifications set read_at = now() where user_id = auth.uid() and read_at is null $$;
revoke all on function public.mark_notifications_read() from public, anon; grant execute on function public.mark_notifications_read() to authenticated;

create or replace function public.trg_notify() returns trigger language plpgsql security definer set search_path = public as $$
declare t text;
begin
  if tg_table_name = 'task_submissions' then
    if new.status <> old.status then
      select title into t from public.reward_campaigns where id = new.campaign_id;
      if new.status = 'approved' then perform public._notify(new.user_id,'reward','Task approved','Your submission for "'||coalesce(t,'a task')||'" was approved and your reward was added.');
      elsif new.status = 'rejected' then perform public._notify(new.user_id,'reward','Task rejected','Your submission for "'||coalesce(t,'a task')||'" was rejected. Reason: '||coalesce(new.reject_reason,'not given')); end if;
    end if;
  elsif tg_table_name = 'withdrawals' then
    if new.status <> old.status then
      perform public._notify(new.user_id,'withdrawal','Withdrawal update','Your withdrawal '||new.reference||' is now: '||replace(new.status,'_',' ')||'.'||case when new.status='rejected' then ' Reason: '||coalesce(new.failure_reason,'not given') else '' end);
    end if;
  elsif tg_table_name = 'memberships' then
    if new.plan_id > 1 then
      select name into t from public.membership_plans where id = new.plan_id;
      perform public._notify(new.user_id,'membership','Membership active','Your '||coalesce(t,'new')||' membership is now active.');
    end if;
  elsif tg_table_name = 'payments' then
    if new.status <> old.status then
      if new.status = 'success' then perform public._notify(new.user_id,'payment','Payment confirmed','Payment '||new.reference||' was confirmed.');
      elsif new.status = 'failed' then perform public._notify(new.user_id,'payment','Payment not completed','Payment '||new.reference||' was not completed.'); end if;
    end if;
  elsif tg_table_name = 'profiles' then
    if new.kyc_status <> old.kyc_status then
      perform public._notify(new.id,'security','Identity verification','Your verification status is now: '||replace(new.kyc_status,'_',' ')||'.');
    end if;
  elsif tg_table_name = 'referral_rewards' then
    if new.status = 'paid' then
      if tg_op = 'UPDATE' then
        if old.status <> 'paid' then
          perform public._notify(new.referrer_id,'referral','Referral reward','A friend you invited qualified. Your referral reward was added.');
          perform public._notify(new.referred_id,'referral','Welcome reward','Your welcome referral reward was added.');
        end if;
      else
        perform public._notify(new.referrer_id,'referral','Referral reward','A friend you invited qualified. Your referral reward was added.');
        perform public._notify(new.referred_id,'referral','Welcome reward','Your welcome referral reward was added.');
      end if;
    end if;
  end if;
  return new;
end $$;
revoke all on function public.trg_notify() from public, anon, authenticated;
do $$ begin
  drop trigger if exists n_sub on public.task_submissions; create trigger n_sub after update on public.task_submissions for each row execute function public.trg_notify();
  drop trigger if exists n_wd on public.withdrawals; create trigger n_wd after update on public.withdrawals for each row execute function public.trg_notify();
  drop trigger if exists n_mem on public.memberships; create trigger n_mem after insert on public.memberships for each row execute function public.trg_notify();
  drop trigger if exists n_pay on public.payments; create trigger n_pay after update on public.payments for each row execute function public.trg_notify();
  drop trigger if exists n_kyc on public.profiles; create trigger n_kyc after update of kyc_status on public.profiles for each row execute function public.trg_notify();
  drop trigger if exists n_ref on public.referral_rewards; create trigger n_ref after insert or update on public.referral_rewards for each row execute function public.trg_notify();
end $$;

-- ===== 3. KYC (manual review now; a verification provider can be added later) =====
create table if not exists public.kyc_submissions (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references public.profiles(id) on delete cascade,
  id_type text not null check (id_type in ('nin','passport','drivers_license','voters_card')),
  front_path text not null, selfie_path text not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')), reject_reason text,
  reviewed_by uuid references public.profiles(id), reviewed_at timestamptz, created_at timestamptz not null default now());
create unique index if not exists one_pending_kyc on public.kyc_submissions(user_id) where status = 'pending';
alter table public.kyc_submissions enable row level security;
drop policy if exists kyc_own on public.kyc_submissions; create policy kyc_own on public.kyc_submissions for select to authenticated using (user_id = auth.uid());
revoke all on public.kyc_submissions from anon, authenticated; grant select on public.kyc_submissions to authenticated;

-- Private bucket: nobody can read documents through a public link. Members may only upload into their own folder.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values ('kyc-documents','kyc-documents',false,5242880,array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = false;
drop policy if exists kyc_upload on storage.objects;
create policy kyc_upload on storage.objects for insert to authenticated with check (bucket_id = 'kyc-documents' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists kyc_staff_read on storage.objects;
create policy kyc_staff_read on storage.objects for select to authenticated using (bucket_id = 'kyc-documents' and public.is_staff(array['admin','super_admin']));

create or replace function public.submit_kyc(p_id_type text, p_front text, p_selfie text) returns public.kyc_submissions
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); k public.kyc_submissions;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if (select kyc_status from public.profiles where id = uid) = 'verified' then raise exception 'already_verified'; end if;
  if p_front not like uid::text || '/%' or p_selfie not like uid::text || '/%' then raise exception 'bad_path'; end if;
  begin insert into public.kyc_submissions(user_id,id_type,front_path,selfie_path) values (uid,p_id_type,p_front,p_selfie) returning * into k;
  exception when unique_violation then raise exception 'already_pending'; end;
  update public.profiles set kyc_status = 'pending' where id = uid;
  return k;
end $$;

-- ===== 4. Staff read access (admin and super_admin only) =====
grant select on public.audit_logs, public.funding_pools to authenticated;
do $$ declare t text; begin
  foreach t in array array['profiles','reward_campaigns','competitions','funding_pools','payments','withdrawals','audit_logs','kyc_submissions','referral_rewards','task_submissions','membership_plans','membership_plan_prices','mining_sessions','prize_awards'] loop
    execute format('drop policy if exists staff_read on public.%I', t);
    execute format('create policy staff_read on public.%I for select to authenticated using (public.is_staff(array[''admin'',''super_admin'']))', t);
  end loop; end $$;

-- ===== 5. Admin functions (every one checks the caller's role; money settings need super_admin) =====
create or replace function public._audit(p_action text, p_table text, p_pk text, p_data jsonb) returns void language sql security definer set search_path = public as $$
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),p_action,p_table,p_pk,p_data) $$;
revoke all on function public._audit(text,text,text,jsonb) from public, anon, authenticated;

create or replace function public.admin_overview() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  return jsonb_build_object(
    'users',(select count(*) from public.profiles), 'new_users_7d',(select count(*) from public.profiles where created_at > now() - interval '7 days'),
    'active_sessions',(select count(*) from public.mining_sessions where status='active'),
    'pending_submissions',(select count(*) from public.task_submissions where status='pending_review'),
    'open_flags',(select count(*) from public.fraud_flags where status='open'),
    'held_referrals',(select count(*) from public.referral_rewards where status='held'),
    'pending_kyc',(select count(*) from public.kyc_submissions where status='pending'),
    'open_withdrawals',(select count(*) from public.withdrawals where status in ('pending','under_review','approved','processing')),
    'paid_memberships',(select count(*) from public.payments where status='success'),
    'ngn_received',(select coalesce(sum(amount_minor),0)/100 from public.payments where status='success' and currency='NGN'));
end $$;

create or replace function public.admin_set_setting(p_key text, p_value numeric) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  update public.reward_settings set value = p_value, updated_at = now() where key = p_key;
  if not found then raise exception 'not_found'; end if;
end $$;
create or replace function public.admin_update_mining(p_enabled boolean, p_rate numeric, p_hours numeric) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  update public.mining_config set enabled = p_enabled, reward_per_hp_hour = p_rate, max_session_hours = p_hours, updated_at = now() where id = 1;
end $$;
create or replace function public.admin_update_withdrawal_config(p_enabled boolean, p_min numeric) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  update public.withdrawal_config set enabled = p_enabled, min_amount_usd = p_min, updated_at = now() where id = 1;
end $$;
create or replace function public.admin_update_payment_config(p_enabled boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  update public.payment_config set enabled = p_enabled where id = 1;
end $$;
create or replace function public.admin_update_plan(p_id smallint, p_price_usd numeric, p_hash_power numeric, p_ngn numeric, p_active boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  update public.membership_plans set price_usd = p_price_usd, hash_power = p_hash_power, is_active = p_active where id = p_id;
  if p_ngn is not null and p_ngn > 0 then
    insert into public.membership_plan_prices(plan_id,currency,amount_minor) values (p_id,'NGN',round(p_ngn*100)::bigint)
    on conflict (plan_id,currency) do update set amount_minor = excluded.amount_minor;
  end if;
end $$;

create or replace function public.admin_save_campaign(p_id uuid, p_kind text, p_title text, p_desc text, p_reward numeric, p_period text, p_review boolean, p_category text, p_active boolean, p_ends timestamptz)
returns uuid language plpgsql security definer set search_path = public as $$
declare rid uuid := p_id;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if rid is null then
    insert into public.reward_campaigns(kind,title,description,reward_hsc,period,requires_review,category,is_active,ends_at)
    values (p_kind,p_title,p_desc,p_reward,p_period,p_review,nullif(p_category,''),p_active,p_ends) returning id into rid;
  else
    update public.reward_campaigns set kind=p_kind,title=p_title,description=p_desc,reward_hsc=p_reward,period=p_period,requires_review=p_review,category=nullif(p_category,''),is_active=p_active,ends_at=p_ends where id=rid;
  end if;
  return rid;
end $$;
create or replace function public.admin_toggle_campaign(p_id uuid, p_active boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  update public.reward_campaigns set is_active = p_active where id = p_id;
end $$;

create or replace function public.admin_update_withdrawal(p_id uuid, p_status text, p_note text) returns void language plpgsql security definer set search_path = public as $$
declare w public.withdrawals;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if p_status not in ('under_review','approved','rejected') then raise exception 'bad_status'; end if;   -- Paid is never set by hand
  select * into w from public.withdrawals where id = p_id for update;
  if not found then raise exception 'not_found'; end if;
  if w.status in ('paid','rejected') then raise exception 'final_status'; end if;
  if w.status = 'processing' then raise exception 'in_progress'; end if;
  if p_status = 'approved' and w.status not in ('pending','under_review') then raise exception 'bad_transition'; end if;
  if p_status = 'rejected' then
    if coalesce(trim(p_note),'') = '' then raise exception 'reason_required'; end if;
    insert into public.cash_ledger(user_id,account,amount,source,withdrawal_id,reference,note) values
      (w.user_id,'held',-w.amount,'withdrawal',w.id,'wd:'||w.id||':rej:h','Withdrawal rejected: funds returned'),
      (w.user_id,'available',w.amount,'withdrawal',w.id,'wd:'||w.id||':rej:a','Withdrawal rejected: funds returned');
  end if;
  update public.withdrawals set status = p_status, failure_reason = case when p_status='rejected' then trim(p_note) else failure_reason end, reviewed_by = auth.uid(), reviewed_at = now(), updated_at = now() where id = p_id;
  perform public._audit('WITHDRAWAL_'||upper(p_status),'withdrawals',p_id::text,jsonb_build_object('note',p_note));
end $$;

-- Only trusted server code (service role) can record a payout as Paid, after the provider confirms settlement.
create or replace function public.mark_withdrawal_paid(p_id uuid, p_provider_ref text, p_settled_amount numeric, p_settled_rate numeric) returns void language plpgsql security definer set search_path = public as $$
declare w public.withdrawals;
begin
  select * into w from public.withdrawals where id = p_id for update;
  if not found or w.status <> 'processing' then raise exception 'not_processing'; end if;
  insert into public.cash_ledger(user_id,account,amount,source,withdrawal_id,reference,note) values
    (w.user_id,'held',-w.amount,'withdrawal',w.id,'wd:'||w.id||':paid:h','Withdrawal paid'),(w.user_id,'paid',w.amount,'withdrawal',w.id,'wd:'||w.id||':paid:p','Withdrawal paid');
  update public.withdrawals set status='paid', provider_reference=p_provider_ref, settled_amount=p_settled_amount, settled_rate=p_settled_rate, completed_at=now(), updated_at=now() where id = p_id;
end $$;
revoke all on function public.mark_withdrawal_paid(uuid,text,numeric,numeric) from public, anon, authenticated;
grant execute on function public.mark_withdrawal_paid(uuid,text,numeric,numeric) to service_role;

create or replace function public.admin_review_kyc(p_id uuid, p_approve boolean, p_reason text) returns void language plpgsql security definer set search_path = public as $$
declare k public.kyc_submissions;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into k from public.kyc_submissions where id = p_id and status = 'pending' for update;
  if not found then raise exception 'not_found'; end if;
  if not p_approve and coalesce(trim(p_reason),'') = '' then raise exception 'reason_required'; end if;
  update public.kyc_submissions set status = case when p_approve then 'approved' else 'rejected' end, reject_reason = case when p_approve then null else trim(p_reason) end, reviewed_by = auth.uid(), reviewed_at = now() where id = p_id;
  update public.profiles set kyc_status = case when p_approve then 'verified' else 'rejected' end where id = k.user_id;
  perform public._audit(case when p_approve then 'KYC_APPROVED' else 'KYC_REJECTED' end,'kyc_submissions',p_id::text,jsonb_build_object('reason',p_reason));
end $$;

create or replace function public.admin_create_pool(p_name text, p_source text) returns uuid language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  insert into public.funding_pools(name,source) values (p_name,p_source) returning id into pid; return pid;
end $$;
create or replace function public.admin_fund_pool(p_pool uuid, p_amount numeric, p_note text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  if p_amount <= 0 or coalesce(trim(p_note),'') = '' then raise exception 'amount_and_evidence_required'; end if;   -- note = where the verified funds came from
  update public.funding_pools set funded_usd = funded_usd + p_amount where id = p_pool and status = 'active';
  if not found then raise exception 'not_found'; end if;
  perform public._audit('POOL_FUNDED','funding_pools',p_pool::text,jsonb_build_object('amount_usd',p_amount,'evidence',p_note));
end $$;

create or replace function public.admin_create_competition(p jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare cid uuid; pr jsonb;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  insert into public.competitions(title,description,rules,metric,starts_at,ends_at,prize_text,prize_type,prize_hsc_total,prize_cash_total,prize_pool_id,eligibility,entry_conditions,distribution_date)
  values (p->>'title',p->>'description',p->>'rules',coalesce(p->>'metric','hashcoin_mined'),(p->>'starts_at')::timestamptz,(p->>'ends_at')::timestamptz,p->>'prize_text',
          coalesce(p->>'prize_type','hsc'),coalesce((p->>'prize_hsc_total')::numeric,0),coalesce((p->>'prize_cash_total')::numeric,0),nullif(p->>'prize_pool_id','')::uuid,
          p->>'eligibility',p->>'entry_conditions',nullif(p->>'distribution_date','')::timestamptz) returning id into cid;
  for pr in select * from jsonb_array_elements(coalesce(p->'prizes','[]'::jsonb)) loop
    insert into public.competition_prizes(competition_id,rank,amount) values (cid,(pr->>'rank')::int,(pr->>'amount')::numeric);
  end loop;
  return cid;
end $$;
create or replace function public.admin_set_published(p_id uuid, p_pub boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  update public.competitions set is_published = p_pub where id = p_id;   -- the database refuses unfunded or unapproved cash competitions
  perform public._audit(case when p_pub then 'COMPETITION_PUBLISHED' else 'COMPETITION_UNPUBLISHED' end,'competitions',p_id::text,'{}'::jsonb);
end $$;

revoke all on function public.admin_overview(), public.admin_set_setting(text,numeric), public.admin_update_mining(boolean,numeric,numeric), public.admin_update_withdrawal_config(boolean,numeric),
  public.admin_update_payment_config(boolean), public.admin_update_plan(smallint,numeric,numeric,numeric,boolean), public.admin_save_campaign(uuid,text,text,text,numeric,text,boolean,text,boolean,timestamptz),
  public.admin_toggle_campaign(uuid,boolean), public.admin_update_withdrawal(uuid,text,text), public.admin_review_kyc(uuid,boolean,text), public.admin_create_pool(text,text),
  public.admin_fund_pool(uuid,numeric,text), public.admin_create_competition(jsonb), public.admin_set_published(uuid,boolean), public.submit_kyc(text,text,text) from public, anon;
grant execute on function public.admin_overview(), public.admin_set_setting(text,numeric), public.admin_update_mining(boolean,numeric,numeric), public.admin_update_withdrawal_config(boolean,numeric),
  public.admin_update_payment_config(boolean), public.admin_update_plan(smallint,numeric,numeric,numeric,boolean), public.admin_save_campaign(uuid,text,text,text,numeric,text,boolean,text,boolean,timestamptz),
  public.admin_toggle_campaign(uuid,boolean), public.admin_update_withdrawal(uuid,text,text), public.admin_review_kyc(uuid,boolean,text), public.admin_create_pool(text,text),
  public.admin_fund_pool(uuid,numeric,text), public.admin_create_competition(jsonb), public.admin_set_published(uuid,boolean), public.submit_kyc(text,text,text) to authenticated;

do $$ declare t text; begin
  foreach t in array array['funding_pools'] loop
    execute format('drop trigger if exists audit_%1$s on public.%1$I', t);
    execute format('create trigger audit_%1$s after insert or update or delete on public.%1$I for each row execute function public.log_config_change()', t);
  end loop; end $$;
