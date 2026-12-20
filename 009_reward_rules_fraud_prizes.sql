-- 009_reward_rules_fraud_prizes.sql | Run AFTER 008. Safe to re-run. Does not delete data.
-- Your decisions: reward amounts, streak rules, referral rewards, task review workflow, fraud controls, funded prizes.

-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('009');

create or replace function public.is_staff(p_roles text[]) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and status = 'active' and role::text = any(p_roles)) $$;
revoke all on function public.is_staff(text[]) from public, anon;
grant execute on function public.is_staff(text[]) to authenticated;

-- ===== 1. Reward settings (the single place amounts and limits live) =====
create table if not exists public.reward_settings (key text primary key, value numeric(18,8) not null check (value >= 0), description text not null, updated_at timestamptz not null default now());
insert into public.reward_settings(key,value,description) values
 ('checkin_daily',1,'Daily check-in reward (HSC)'),
 ('checkin_bonus_7',5,'Bonus on day 7 of a streak cycle (HSC)'),
 ('checkin_bonus_30',20,'Bonus on day 30 of a streak cycle (HSC)'),
 ('task_simple',2,'Simple in-platform task (HSC)'),
 ('task_educational',3,'Educational task or quiz (HSC)'),
 ('challenge_min',5,'Special challenge minimum (HSC)'), ('challenge_max',10,'Special challenge maximum (HSC)'),
 ('promo_min',5,'Approved promotional task minimum (HSC)'), ('promo_max',10,'Approved promotional task maximum (HSC)'),
 ('referral_referrer',10,'Referrer reward (HSC)'), ('referral_welcome',5,'Welcome reward for the invited member (HSC)'),
 ('referral_daily_cap',10,'Max referral rewards released per referrer per 24 hours (PROPOSED, needs your approval)'),
 ('risk_flag_threshold',50,'Risk score that opens a fraud-review flag (PROPOSED)'),
 ('risk_device_limit',2,'Other accounts sharing a device before it adds risk (PROPOSED)'),
 ('risk_ip_limit',3,'Other accounts sharing an IP in 7 days before it adds risk (PROPOSED)')
on conflict (key) do nothing;
alter table public.reward_settings enable row level security;
drop policy if exists rs_read on public.reward_settings; create policy rs_read on public.reward_settings for select to authenticated using (true);
revoke all on public.reward_settings from anon, authenticated; grant select on public.reward_settings to authenticated;

alter table public.reward_campaigns add column if not exists category text check (category in ('simple','educational','challenge','promotional'));
create or replace function public.validate_campaign_reward() returns trigger language plpgsql as $$
declare lo numeric; hi numeric;
begin
  if new.category is null then return new; end if;
  if new.category='simple' then select value into lo from public.reward_settings where key='task_simple'; hi := lo;
  elsif new.category='educational' then select value into lo from public.reward_settings where key='task_educational'; hi := lo;
  elsif new.category='challenge' then select value into lo from public.reward_settings where key='challenge_min'; select value into hi from public.reward_settings where key='challenge_max';
  else select value into lo from public.reward_settings where key='promo_min'; select value into hi from public.reward_settings where key='promo_max'; end if;
  if new.reward_hsc < lo or new.reward_hsc > hi then raise exception 'reward_out_of_range'; end if;
  return new;
end $$;
drop trigger if exists campaign_reward_check on public.reward_campaigns;
create trigger campaign_reward_check before insert or update on public.reward_campaigns for each row execute function public.validate_campaign_reward();

-- ===== 2. Daily check-in with streaks =====
-- Rules: one check-in per UTC day. Checking in the day after your last check-in extends the streak. Missing a full
-- UTC day resets the streak to 1. Streaks run in 30-day cycles: day 7 and day 30 of each cycle pay a bonus.
create table if not exists public.checkin_state (user_id uuid primary key references public.profiles(id) on delete cascade, streak integer not null default 0, best integer not null default 0, last_date date);
alter table public.checkin_state enable row level security;
drop policy if exists ck_own on public.checkin_state; create policy ck_own on public.checkin_state for select to authenticated using (user_id = auth.uid());
revoke all on public.checkin_state from anon, authenticated; grant select on public.checkin_state to authenticated;

create or replace function public.daily_checkin() returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); today date := (now() at time zone 'UTC')::date; st public.checkin_state; ns integer; cyc integer;
        base numeric; b7 numeric; b30 numeric; bonus numeric := 0;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  insert into public.checkin_state(user_id) values (uid) on conflict do nothing;
  select * into st from public.checkin_state where user_id=uid for update;
  if st.last_date = today then raise exception 'already_checked_in'; end if;
  ns := case when st.last_date = today - 1 then st.streak + 1 else 1 end;
  cyc := ((ns - 1) % 30) + 1;
  select value into base from public.reward_settings where key='checkin_daily';
  select value into b7 from public.reward_settings where key='checkin_bonus_7';
  select value into b30 from public.reward_settings where key='checkin_bonus_30';
  if base > 0 then
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (uid,base,'reward','checkin:'||uid||':'||today,'Daily check-in');
  end if;
  if cyc = 7 and b7 > 0 then bonus := b7;
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (uid,b7,'reward','checkin7:'||uid||':'||today,'7-day streak bonus'); end if;
  if cyc = 30 and b30 > 0 then bonus := b30;
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (uid,b30,'reward','checkin30:'||uid||':'||today,'30-day streak bonus'); end if;
  update public.checkin_state set streak=ns, best=greatest(best,ns), last_date=today where user_id=uid;
  return jsonb_build_object('streak',ns,'reward',base,'bonus',bonus);
end $$;

-- ===== 3. Task submissions with administrator review =====
create table if not exists public.task_submissions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  campaign_id uuid not null references public.reward_campaigns(id),
  evidence_text text, evidence_url text,
  status text not null default 'pending_review' check (status in ('pending_review','approved','rejected')),
  reject_reason text, reviewed_by uuid references public.profiles(id), reviewed_at timestamptz,
  created_at timestamptz not null default now());
create unique index if not exists one_open_submission on public.task_submissions(user_id, campaign_id) where status in ('pending_review','approved');
alter table public.task_submissions enable row level security;
drop policy if exists ts_own on public.task_submissions; create policy ts_own on public.task_submissions for select to authenticated using (user_id = auth.uid());
revoke all on public.task_submissions from anon, authenticated; grant select on public.task_submissions to authenticated;

create or replace function public.submit_task(p_campaign uuid, p_text text, p_url text) returns public.task_submissions
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); c public.reward_campaigns; s public.task_submissions;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  select * into c from public.reward_campaigns where id=p_campaign and is_active and requires_review
    and (starts_at is null or starts_at <= now()) and (ends_at is null or ends_at > now());
  if not found then raise exception 'campaign_unavailable'; end if;
  if length(coalesce(trim(p_text),'')) < 10 and coalesce(p_url,'') !~ '^https://' then raise exception 'evidence_required'; end if;
  begin insert into public.task_submissions(user_id,campaign_id,evidence_text,evidence_url) values (uid,p_campaign,left(trim(p_text),1000),left(p_url,500)) returning * into s;
  exception when unique_violation then raise exception 'already_submitted'; end;
  return s;
end $$;

create or replace function public.admin_pending_submissions() returns table(id uuid, user_name text, email text, campaign_title text, reward_hsc numeric, evidence_text text, evidence_url text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff(array['support','admin','super_admin']) then raise exception 'not_authorized'; end if;
  return query select s.id, p.full_name, p.email, c.title, c.reward_hsc, s.evidence_text, s.evidence_url, s.created_at
    from public.task_submissions s join public.profiles p on p.id=s.user_id join public.reward_campaigns c on c.id=s.campaign_id
    where s.status='pending_review' order by s.created_at;
end $$;

create or replace function public.admin_review_submission(p_id uuid, p_approve boolean, p_reason text) returns public.task_submissions
language plpgsql security definer set search_path = public as $$
declare s public.task_submissions; c public.reward_campaigns;
begin
  if not public.is_staff(array['support','admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into s from public.task_submissions where id=p_id for update;
  if not found then raise exception 'not_found'; end if;
  if s.status <> 'pending_review' then raise exception 'already_reviewed'; end if;
  select * into c from public.reward_campaigns where id=s.campaign_id;
  if p_approve then
    update public.task_submissions set status='approved', reviewed_by=auth.uid(), reviewed_at=now() where id=p_id returning * into s;
    if c.reward_hsc > 0 then
      insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (s.user_id,c.reward_hsc,'reward','task:'||s.id,c.title) on conflict (reference) do nothing;
    end if;
  else
    if coalesce(trim(p_reason),'') = '' then raise exception 'reason_required'; end if;
    update public.task_submissions set status='rejected', reject_reason=trim(p_reason), reviewed_by=auth.uid(), reviewed_at=now() where id=p_id returning * into s;
  end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),case when p_approve then 'APPROVE_TASK' else 'REJECT_TASK' end,'task_submissions',p_id::text,to_jsonb(s));
  return s;
end $$;

-- ===== 4. Fraud signals, risk scoring and review (flags only: nothing is banned automatically) =====
alter table public.profiles add column if not exists phone text, add column if not exists phone_verified boolean not null default false, add column if not exists referral_source text;
create unique index if not exists profiles_verified_phone_uq on public.profiles(phone) where phone_verified and phone is not null;

create table if not exists public.fraud_salt (id smallint primary key check (id=1), salt text not null);
insert into public.fraud_salt(id,salt) values (1, md5(random()::text || clock_timestamp()::text)) on conflict (id) do nothing;
create table if not exists public.device_signals (
  id bigint generated always as identity primary key, user_id uuid not null references public.profiles(id) on delete cascade,
  fp_hash text not null, ip_hash text not null default '', first_seen timestamptz not null default now(), last_seen timestamptz not null default now(),
  unique (user_id, fp_hash, ip_hash));
create index if not exists device_fp_idx on public.device_signals(fp_hash); create index if not exists device_ip_idx on public.device_signals(ip_hash);
create table if not exists public.risk_scores (user_id uuid primary key references public.profiles(id) on delete cascade, score integer not null default 0, reasons jsonb not null default '[]', updated_at timestamptz not null default now());
create table if not exists public.fraud_flags (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null, severity text not null default 'medium' check (severity in ('low','medium','high')), details jsonb not null default '{}',
  status text not null default 'open' check (status in ('open','dismissed','confirmed')),
  created_at timestamptz not null default now(), reviewed_by uuid references public.profiles(id), reviewed_at timestamptz, decision_note text);
create index if not exists fraud_flags_open_idx on public.fraud_flags(status, created_at desc);
alter table public.fraud_salt enable row level security; alter table public.device_signals enable row level security;
alter table public.risk_scores enable row level security; alter table public.fraud_flags enable row level security;
revoke all on public.fraud_salt, public.device_signals, public.risk_scores, public.fraud_flags from anon, authenticated;   -- admins use the functions below

create or replace function public._refresh_risk(p_uid uuid) returns void language plpgsql security definer set search_path = public as $$
declare dl int; il int; th int; dev int; ipn int; refdev int; sc int := 0; rs jsonb := '[]'; refr uuid;
begin
  select value::int into dl from public.reward_settings where key='risk_device_limit';
  select value::int into il from public.reward_settings where key='risk_ip_limit';
  select value::int into th from public.reward_settings where key='risk_flag_threshold';
  select count(distinct o.user_id) into dev from public.device_signals m join public.device_signals o on o.fp_hash=m.fp_hash and o.user_id<>m.user_id where m.user_id=p_uid;
  select count(distinct o.user_id) into ipn from public.device_signals m join public.device_signals o on o.ip_hash=m.ip_hash and o.user_id<>m.user_id and m.ip_hash<>''
    where m.user_id=p_uid and o.last_seen > now() - interval '7 days';
  select referred_by into refr from public.profiles where id=p_uid;
  select count(*) into refdev from public.device_signals m join public.device_signals o on o.fp_hash=m.fp_hash and o.user_id=refr where m.user_id=p_uid and refr is not null;
  if dev >= dl then sc := sc + 30; rs := rs || jsonb_build_array('shared_device:'||dev); end if;
  if ipn >= il then sc := sc + 20; rs := rs || jsonb_build_array('shared_ip:'||ipn); end if;
  if refdev > 0 then sc := sc + 40; rs := rs || jsonb_build_array('referrer_same_device'); end if;
  insert into public.risk_scores(user_id,score,reasons,updated_at) values (p_uid,sc,rs,now())
    on conflict (user_id) do update set score=excluded.score, reasons=excluded.reasons, updated_at=now();
  if sc >= th and not exists (select 1 from public.fraud_flags where user_id=p_uid and kind='risk_score' and status='open') then
    insert into public.fraud_flags(user_id,kind,severity,details) values (p_uid,'risk_score',case when sc>=70 then 'high' else 'medium' end,jsonb_build_object('score',sc,'reasons',rs));
  end if;
end $$;
revoke all on function public._refresh_risk(uuid) from public, anon, authenticated;

create or replace function public.record_signal(p_fp text) returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); ip text; salt text; h text;
begin
  if uid is null or coalesce(p_fp,'') !~ '^[0-9a-f]{64}$' then return; end if;
  select s.salt into salt from public.fraud_salt s where id=1;
  begin ip := trim(split_part(coalesce(current_setting('request.headers',true)::json->>'x-forwarded-for',''),',',1)); exception when others then ip := ''; end;
  h := case when ip = '' then '' else md5(salt || ip) end;
  insert into public.device_signals(user_id,fp_hash,ip_hash) values (uid,p_fp,h)
    on conflict (user_id,fp_hash,ip_hash) do update set last_seen=now();
  perform public._refresh_risk(uid);
end $$;
revoke all on function public.record_signal(text) from public, anon; grant execute on function public.record_signal(text) to authenticated;

create or replace function public.admin_fraud_queue() returns table(flag_id uuid, user_id uuid, name text, email text, kind text, severity text, score integer, details jsonb, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  return query select f.id,f.user_id,p.full_name,p.email,f.kind,f.severity,coalesce(r.score,0),f.details,f.created_at
    from public.fraud_flags f join public.profiles p on p.id=f.user_id left join public.risk_scores r on r.user_id=f.user_id
    where f.status='open' order by (f.severity='high') desc, f.created_at;
end $$;
create or replace function public.admin_resolve_flag(p_flag uuid, p_status text, p_note text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if p_status not in ('dismissed','confirmed') then raise exception 'bad_status'; end if;
  update public.fraud_flags set status=p_status, reviewed_by=auth.uid(), reviewed_at=now(), decision_note=p_note where id=p_flag and status='open';
  if not found then raise exception 'not_found'; end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'RESOLVE_FLAG','fraud_flags',p_flag::text,jsonb_build_object('status',p_status,'note',p_note));
end $$;
create or replace function public.admin_set_account_status(p_user uuid, p_status text, p_note text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if coalesce(trim(p_note),'') = '' then raise exception 'note_required'; end if;
  update public.profiles set status = p_status::public.account_status where id = p_user;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'SET_ACCOUNT_STATUS','profiles',p_user::text,jsonb_build_object('status',p_status,'note',p_note));
end $$;

-- ===== 5. Referrals: record source, qualification and rewards; hold suspicious ones for review =====
alter table public.referral_config add column if not exists initialized boolean not null default false;
update public.referral_config set enabled = true, initialized = true where id=1 and not initialized;   -- one-time: your approved setup
alter table public.referral_rewards add column if not exists welcome_amount numeric(18,8) not null default 0;
alter table public.referral_rewards add column if not exists status text not null default 'paid' check (status in ('paid','held'));
alter table public.referral_rewards add column if not exists qualified_at timestamptz not null default now();

create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path = public as $$
declare code text; ref_id uuid; given text := upper(coalesce(new.raw_user_meta_data->>'referral_code',''));
begin
  loop code := upper(substr(replace(gen_random_uuid()::text,'-',''),1,8)); exit when not exists (select 1 from public.profiles where referral_code = code); end loop;
  if given <> '' then select id into ref_id from public.profiles where referral_code = given; end if;
  insert into public.profiles(id,email,full_name,referral_code,referred_by,referral_source)
  values (new.id,new.email,coalesce(new.raw_user_meta_data->>'full_name',''),code,ref_id,nullif(given,'')) on conflict (id) do nothing;
  return new;
end $$;

create or replace function public._pay_referral(p_ref uuid, p_referred uuid, p_a numeric, p_w numeric) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_a > 0 then insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (p_ref,p_a,'referral','referral:'||p_referred,'Referral reward') on conflict (reference) do nothing; end if;
  if p_w > 0 then insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (p_referred,p_w,'referral','referral_welcome:'||p_referred,'Welcome referral reward') on conflict (reference) do nothing; end if;
end $$;
revoke all on function public._pay_referral(uuid,uuid,numeric,numeric) from public, anon, authenticated;

create or replace function public.referral_after_session() returns trigger language plpgsql security definer set search_path = public as $$
declare en boolean; ref uuid; a numeric; w numeric; cap numeric; th numeric; recent int; held boolean;
begin
  if new.status='completed' and old.status='active' and new.reward > 0 then
    select enabled into en from public.referral_config where id=1;
    if en then
      select referred_by into ref from public.profiles where id=new.user_id;
      if ref is not null and ref <> new.user_id
         and exists (select 1 from auth.users where id=new.user_id and email_confirmed_at is not null)
         and exists (select 1 from public.profiles where id=ref and status='active') then
        select value into a from public.reward_settings where key='referral_referrer';
        select value into w from public.reward_settings where key='referral_welcome';
        select value into cap from public.reward_settings where key='referral_daily_cap';
        select value into th from public.reward_settings where key='risk_flag_threshold';
        select count(*) into recent from public.referral_rewards where referrer_id=ref and status='paid' and created_at > now() - interval '24 hours';
        held := recent >= cap or coalesce((select score from public.risk_scores where user_id=new.user_id),0) >= th
                              or coalesce((select score from public.risk_scores where user_id=ref),0) >= th;
        insert into public.referral_rewards(referrer_id,referred_id,amount,welcome_amount,status) values (ref,new.user_id,greatest(a,0.00000001),w,case when held then 'held' else 'paid' end)
          on conflict (referred_id) do nothing;
        if found then
          if held then insert into public.fraud_flags(user_id,kind,severity,details) values (ref,'referral_held','medium',jsonb_build_object('referred_id',new.user_id));
          else perform public._pay_referral(ref,new.user_id,a,w); end if;
        end if;
      end if;
    end if;
  end if;
  return new;
end $$;
revoke all on function public.referral_after_session() from public, anon, authenticated;

create or replace function public.admin_release_referral(p_referred uuid) returns void language plpgsql security definer set search_path = public as $$
declare r public.referral_rewards;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into r from public.referral_rewards where referred_id=p_referred and status='held' for update;
  if not found then raise exception 'not_found'; end if;
  update public.referral_rewards set status='paid' where referred_id=p_referred;
  perform public._pay_referral(r.referrer_id,r.referred_id,r.amount,r.welcome_amount);
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'RELEASE_REFERRAL','referral_rewards',p_referred::text,to_jsonb(r));
end $$;

-- ===== 6. Competition prizes: HSC by default, cash only from an approved, funded pool =====
alter table public.competitions add column if not exists prize_type text not null default 'hsc' check (prize_type in ('hsc','cash'));
alter table public.competitions add column if not exists prize_hsc_total numeric(18,8) not null default 0 check (prize_hsc_total >= 0);
alter table public.competitions add column if not exists prize_cash_total numeric(14,2) not null default 0 check (prize_cash_total >= 0);
alter table public.competitions add column if not exists prize_pool_id uuid references public.funding_pools(id);
alter table public.competitions add column if not exists eligibility text, add column if not exists entry_conditions text, add column if not exists distribution_date timestamptz;
alter table public.competitions add column if not exists approved_by uuid references public.profiles(id), add column if not exists approved_at timestamptz;
create table if not exists public.competition_prizes (competition_id uuid not null references public.competitions(id) on delete cascade, rank integer not null check (rank > 0), amount numeric(18,8) not null check (amount > 0), primary key (competition_id, rank));
create table if not exists public.prize_awards (
  id uuid primary key default gen_random_uuid(), competition_id uuid not null references public.competitions(id), user_id uuid not null references public.profiles(id),
  rank integer not null, prize_type text not null check (prize_type in ('hsc','cash')), amount numeric(18,8) not null check (amount > 0),
  status text not null default 'pending_approval' check (status in ('pending_approval','approved')), reference text not null unique,
  created_at timestamptz not null default now(), approved_by uuid references public.profiles(id), approved_at timestamptz, unique (competition_id, user_id));

create or replace function public.guard_competition_publish() returns trigger language plpgsql security definer set search_path = public as $$
declare free numeric;
begin
  if new.is_published and new.prize_type = 'cash' then
    if new.prize_pool_id is null or new.prize_cash_total <= 0 or new.approved_by is null then raise exception 'cash_competition_needs_pool_and_approval'; end if;
    select p.funded_usd - coalesce((select sum(c.prize_cash_total) from public.competitions c where c.prize_pool_id=p.id and c.is_published and c.prize_type='cash' and c.id <> new.id),0)
      into free from public.funding_pools p where p.id=new.prize_pool_id and p.status='active';
    if free is null or free < new.prize_cash_total then raise exception 'prize_pool_underfunded'; end if;
  end if;
  return new;
end $$;
drop trigger if exists competition_publish_guard on public.competitions;
create trigger competition_publish_guard before insert or update on public.competitions for each row execute function public.guard_competition_publish();

create or replace function public.admin_approve_competition(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  update public.competitions set approved_by=auth.uid(), approved_at=now() where id=p_id;
  insert into public.audit_logs(actor_id,action,table_name,row_pk) values (auth.uid(),'APPROVE_COMPETITION','competitions',p_id::text);
end $$;

create or replace function public._competition_ranking(p_id uuid) returns table(rank bigint, user_id uuid, score numeric)
language sql stable security definer set search_path = public as $$
  select dense_rank() over (order by t.score desc)::bigint, t.uid, round(t.score,4) from (
    select e.user_id as uid, case when c.metric='hashcoin_mined' then coalesce(sum(ms.reward),0)
           else coalesce(sum(extract(epoch from (ms.ended_at - ms.started_at))),0)/3600 end as score
    from public.competition_entries e join public.competitions c on c.id=e.competition_id
    left join public.mining_sessions ms on ms.user_id=e.user_id and ms.status='completed' and ms.started_at >= e.joined_at and ms.ended_at >= c.starts_at and ms.ended_at <= c.ends_at
    where e.competition_id = p_id group by e.user_id, c.metric) t $$;
revoke all on function public._competition_ranking(uuid) from public, anon, authenticated;

create or replace function public.competition_leaderboard(p_id uuid) returns table(rank bigint, name text, score numeric, is_me boolean)
language sql stable security definer set search_path = public as $$
  select r.rank, public.display_name(p.full_name), r.score, r.user_id = auth.uid()
  from public._competition_ranking(p_id) r join public.profiles p on p.id=r.user_id
  where exists (select 1 from public.competitions where id=p_id and is_published) order by r.rank, 2 limit 100 $$;

create or replace function public.admin_create_awards(p_id uuid) returns integer language plpgsql security definer set search_path = public as $$
declare c public.competitions; n integer;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into c from public.competitions where id=p_id;
  if not found or c.ends_at > now() then raise exception 'competition_not_finished'; end if;
  insert into public.prize_awards(competition_id,user_id,rank,prize_type,amount,reference)
  select p_id, r.user_id, r.rank::int, c.prize_type, cp.amount, 'prize:'||p_id||':'||r.user_id
  from public._competition_ranking(p_id) r join public.competition_prizes cp on cp.competition_id=p_id and cp.rank=r.rank
  on conflict do nothing;
  get diagnostics n = row_count; return n;
end $$;

create or replace function public.admin_approve_award(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
declare a public.prize_awards; c public.competitions; pool public.funding_pools; used numeric;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into a from public.prize_awards where id=p_id for update;
  if not found or a.status <> 'pending_approval' then raise exception 'not_pending'; end if;
  select * into c from public.competitions where id=a.competition_id;
  if a.prize_type = 'hsc' then
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (a.user_id,a.amount,'reward',a.reference,'Competition prize') on conflict (reference) do nothing;
  else
    if c.approved_by is null or c.prize_pool_id is null then raise exception 'cash_competition_needs_pool_and_approval'; end if;
    select * into pool from public.funding_pools where id=c.prize_pool_id and status='active';
    if not found then raise exception 'prize_pool_unavailable'; end if;
    select coalesce(sum(amount),0) into used from public.prize_awards where competition_id=c.id and status='approved';
    if used + a.amount > c.prize_cash_total then raise exception 'exceeds_prize_pool'; end if;
    insert into public.cash_ledger(user_id,account,amount,source,pool_id,reference,note) values (a.user_id,'available',a.amount,pool.source,pool.id,a.reference,'Competition cash prize') on conflict (reference) do nothing;
  end if;
  update public.prize_awards set status='approved', approved_by=auth.uid(), approved_at=now() where id=p_id;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'APPROVE_AWARD','prize_awards',p_id::text,to_jsonb(a));
end $$;

alter table public.competition_prizes enable row level security; alter table public.prize_awards enable row level security;
drop policy if exists cprz_read on public.competition_prizes; create policy cprz_read on public.competition_prizes for select to authenticated using (exists (select 1 from public.competitions c where c.id=competition_id and c.is_published));
drop policy if exists award_own on public.prize_awards; create policy award_own on public.prize_awards for select to authenticated using (user_id = auth.uid());
revoke all on public.competition_prizes, public.prize_awards from anon, authenticated; grant select on public.competition_prizes, public.prize_awards to authenticated;

-- ===== Grants for user and admin functions (admin ones check the caller's role inside) =====
revoke all on function public.daily_checkin(), public.submit_task(uuid,text,text), public.admin_pending_submissions(), public.admin_review_submission(uuid,boolean,text),
  public.admin_fraud_queue(), public.admin_resolve_flag(uuid,text,text), public.admin_set_account_status(uuid,text,text), public.admin_release_referral(uuid),
  public.admin_approve_competition(uuid), public.competition_leaderboard(uuid), public.admin_create_awards(uuid), public.admin_approve_award(uuid) from public, anon;
grant execute on function public.daily_checkin(), public.submit_task(uuid,text,text), public.admin_pending_submissions(), public.admin_review_submission(uuid,boolean,text),
  public.admin_fraud_queue(), public.admin_resolve_flag(uuid,text,text), public.admin_set_account_status(uuid,text,text), public.admin_release_referral(uuid),
  public.admin_approve_competition(uuid), public.competition_leaderboard(uuid), public.admin_create_awards(uuid), public.admin_approve_award(uuid) to authenticated;

do $$ declare t text; begin
  foreach t in array array['reward_settings','competition_prizes'] loop
    execute format('drop trigger if exists audit_%1$s on public.%1$I', t);
    execute format('create trigger audit_%1$s after insert or update or delete on public.%1$I for each row execute function public.log_config_change()', t);
  end loop; end $$;

-- Record that this migration finished.
select public.hc_record_migration('009','009_reward_rules_fraud_prizes.sql');
