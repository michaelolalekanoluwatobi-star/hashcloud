-- 013_mining_engine_multipliers.sql | Run AFTER 012. Safe to re-run. Deletes nothing.
-- Phase 5 + 6: continuous per-second HashMine accrual, automatic and manual modes (same rate), 24-hour sessions,
-- 30-day membership expiry (back to Free), and 2X (24h) / 3X (12h) multipliers where the highest wins and nothing stacks.
-- Mining stays CLOSED until you switch "Mining enabled" on in the admin page.

-- ===== 1. Approved HashPower schedule (base rate stays 0.01 HSC per HP per hour, editable) =====
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('013');

update public.membership_plans p set hash_power = v.hp from (values (1,1),(2,10),(3,30),(4,75),(5,150),(6,300)) as v(id,hp)
 where p.id = v.id and p.hash_power is distinct from v.hp;
update public.mining_config set reward_per_hp_hour = 0.01 where id = 1 and reward_per_hp_hour = 0;
insert into public.reward_settings(key,value,description) values
 ('boost_2x_hours',24,'How long a 2X boost lasts (hours)'),('boost_3x_hours',12,'How long a 3X boost lasts (hours)') on conflict (key) do nothing;

-- ===== 2. Columns =====
alter table public.profiles add column if not exists mining_mode text not null default 'manual' check (mining_mode in ('auto','manual'));
alter table public.mining_sessions add column if not exists valid_until timestamptz;
alter table public.mining_sessions add column if not exists claimed numeric(18,8) not null default 0;
alter table public.mining_sessions add column if not exists claimed_bonus numeric(18,8) not null default 0;
alter table public.mining_sessions add column if not exists mode text not null default 'manual' check (mode in ('auto','manual'));
alter table public.mining_sessions add column if not exists last_credit_at timestamptz;
update public.mining_sessions set claimed = reward where status = 'completed' and claimed = 0 and reward > 0;   -- old sessions were fully credited already
update public.mining_sessions set valid_until = started_at + make_interval(secs => max_seconds) where valid_until is null;
alter table public.reward_campaigns add column if not exists boost_multiplier numeric(4,2) check (boost_multiplier in (2,3));

-- ===== 3. Multipliers (history is kept; revoking only shortens the end time) =====
create table if not exists public.mining_multipliers (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references public.profiles(id) on delete cascade,
  multiplier numeric(4,2) not null check (multiplier in (2,3)), source text not null check (source in ('admin','task','campaign')),
  source_ref text, reason text, starts_at timestamptz not null default now(), ends_at timestamptz not null,
  status text not null default 'active' check (status in ('active','revoked')),
  granted_by uuid references public.profiles(id), revoked_by uuid references public.profiles(id), revoked_at timestamptz,
  created_at timestamptz not null default now(), check (ends_at > starts_at));
create unique index if not exists mining_multipliers_ref_uq on public.mining_multipliers(source, source_ref) where source_ref is not null;
create index if not exists mining_multipliers_user_idx on public.mining_multipliers(user_id, ends_at);
alter table public.mining_multipliers enable row level security;
drop policy if exists mm_own on public.mining_multipliers; create policy mm_own on public.mining_multipliers for select to authenticated using (user_id = auth.uid());
drop policy if exists staff_read on public.mining_multipliers; create policy staff_read on public.mining_multipliers for select to authenticated using (public.is_staff(array['support','admin','super_admin']));
revoke all on public.mining_multipliers from anon, authenticated; grant select on public.mining_multipliers to authenticated;

-- ===== 4. The ONE accrual calculation =====
-- Effective seconds = seconds x applicable multiplier, where the applicable multiplier is the HIGHEST active boost
-- (never added together). The window is cut at every boost start and end so each piece uses exactly one multiplier.
create or replace function public._boosted_seconds(p_user uuid, p_from timestamptz, p_to timestamptz) returns numeric language sql stable as $$
  with g as (select greatest(starts_at,p_from) as s, least(ends_at,p_to) as e, multiplier from public.mining_multipliers
             where user_id = p_user and starts_at < p_to and ends_at > p_from),
  pts as (select p_from as t union select p_to union select s from g union select e from g),
  seg as (select t as a, lead(t) over (order by t) as b from pts),
  calc as (select a, b, coalesce((select max(g.multiplier) from g where g.s <= seg.a and g.e >= seg.b),1) as m from seg where b is not null)
  select case when p_to <= p_from then 0::numeric else coalesce(sum(m * extract(epoch from (b - a))::numeric),0) end from calc $$;

-- HSC = HashPower x rate per HP per hour / 3600 x effective seconds, rounded DOWN to 8 places so rounding never adds HSC.
create or replace function public._session_accrual(s public.mining_sessions, p_at timestamptz default now()) returns table(total numeric, bonus numeric)
language plpgsql stable as $$
declare stop_t timestamptz; r numeric; plain numeric; eff numeric; base numeric; tot numeric;
begin
  stop_t := least(p_at, coalesce(s.ended_at, s.valid_until), s.valid_until);
  if stop_t <= s.started_at then return query select 0::numeric, 0::numeric; return; end if;
  r := s.hash_power * s.reward_rate / 3600;
  plain := extract(epoch from (stop_t - s.started_at))::numeric;
  eff := public._boosted_seconds(s.user_id, s.started_at, stop_t);
  base := trunc(r * plain, 8); tot := trunc(r * eff, 8);
  return query select tot, greatest(tot - base, 0);
end $$;

-- ===== 5. Closing and crediting sessions (server clock only; each credit has a unique reference) =====
create or replace function public._close_session(p_id uuid, p_end timestamptz) returns void language plpgsql security definer set search_path = public as $$
declare s public.mining_sessions; a record; e timestamptz;
begin
  select * into s from public.mining_sessions where id = p_id and status = 'active' for update;
  if not found then return; end if;
  e := least(p_end, s.valid_until);
  select * into a from public._session_accrual(s, e);
  update public.mining_sessions set status = 'completed', ended_at = e, reward = a.total where id = p_id;   -- one update: the referral trigger needs status and reward together
end $$;
create or replace function public._close_if_due(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
declare v timestamptz;
begin select valid_until into v from public.mining_sessions where id = p_id and status = 'active';
  if found and now() >= v then perform public._close_session(p_id, v); end if; end $$;

create or replace function public._credit_session(p_id uuid, p_force boolean) returns numeric language plpgsql security definer set search_path = public as $$
declare s public.mining_sessions; a record; due numeric; bonus_due numeric; base_due numeric; credited numeric := 0;
begin
  select * into s from public.mining_sessions where id = p_id for update;
  if not found then return 0; end if;
  select * into a from public._session_accrual(s, now());
  due := a.total - s.claimed;
  if due > 0 and (p_force or s.status = 'completed' or s.last_credit_at is null or now() - s.last_credit_at >= interval '60 seconds') then
    bonus_due := greatest(a.bonus - s.claimed_bonus, 0); base_due := due - bonus_due;
    if base_due > 0 then
      insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (s.user_id, base_due,'mining','mine:'||s.id||':b:'||(s.claimed - s.claimed_bonus + base_due)::text,'HashMine') on conflict (reference) do nothing; end if;
    if bonus_due > 0 then
      insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (s.user_id, bonus_due,'mining','mine:'||s.id||':x:'||(s.claimed_bonus + bonus_due)::text,'HashMine boost bonus (2X/3X)') on conflict (reference) do nothing; end if;
    update public.mining_sessions set claimed = a.total, claimed_bonus = s.claimed_bonus + bonus_due, last_credit_at = now() where id = s.id;
    credited := due;
    if s.status = 'completed' and s.last_credit_at is null then perform public._notify(s.user_id,'mining','Mining session complete','+'||trim(to_char(round(a.total,4),'FM999999990.0099'))||' HSC from your session.'); end if;
  end if;
  return credited;
end $$;

create or replace function public._start_session(p_user uuid, p_at timestamptz, p_mode text) returns public.mining_sessions language plpgsql security definer set search_path = public as $$
declare cfg public.mining_config; mem record; vu timestamptz; s public.mining_sessions;
begin
  select * into cfg from public.mining_config where id = 1;
  select pl.hash_power as hp, ms.expires_at as exp into mem from public.memberships ms join public.membership_plans pl on pl.id = ms.plan_id
    where ms.user_id = p_user and ms.status = 'active' and (ms.expires_at is null or ms.expires_at > p_at) limit 1;
  if not found or mem.hp is null or mem.hp <= 0 then raise exception 'no_membership'; end if;
  vu := least(p_at + make_interval(secs => (cfg.max_session_hours * 3600)::int), coalesce(mem.exp, 'infinity'::timestamptz));
  begin
    insert into public.mining_sessions(user_id,hash_power,reward_rate,max_seconds,started_at,valid_until,mode)
    values (p_user, mem.hp, cfg.reward_per_hp_hour, (cfg.max_session_hours * 3600)::int, p_at, vu, p_mode) returning * into s;
  exception when unique_violation then raise exception 'already_active'; end;
  return s;
end $$;

-- ===== 6. Paid memberships end after 30 days and the member returns to Free =====
create or replace function public._expire_user_memberships(p_user uuid) returns void language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  with ex as (update public.memberships set status = 'expired' where user_id = p_user and status = 'active' and expires_at is not null and expires_at <= now() returning 1)
  select count(*) into n from ex;
  if n > 0 then
    if not exists (select 1 from public.memberships where user_id = p_user and status = 'active') then insert into public.memberships(user_id,plan_id) values (p_user,1); end if;
    perform public._notify(p_user,'membership','Membership expired','Your paid membership has ended and you are back on Free Cloud. Renew or upgrade any time.');
  end if;
end $$;

-- ===== 7. Keeping everything up to date (runs when a member opens the app, and every 2 minutes on a schedule) =====
create or replace function public._maintain_user(p_uid uuid) returns void language plpgsql security definer set search_path = public as $$
declare cfg public.mining_config; r record; prof record; last_s public.mining_sessions; s public.mining_sessions; start_at timestamptz; i integer;
begin
  perform public._expire_user_memberships(p_uid);
  select * into cfg from public.mining_config where id = 1;
  select * into prof from public.profiles where id = p_uid;
  if prof.status <> 'active' then return; end if;
  for r in select id, mode from public.mining_sessions where user_id = p_uid and (status = 'active' or claimed < reward) order by started_at loop
    perform public._close_if_due(r.id);
    if cfg.enabled and r.mode = 'auto' then perform public._credit_session(r.id, false); end if;
  end loop;
  if cfg.enabled and prof.mining_mode = 'auto' then
    for i in 1..32 loop
      exit when exists (select 1 from public.mining_sessions where user_id = p_uid and status = 'active');
      select * into last_s from public.mining_sessions where user_id = p_uid order by started_at desc limit 1;
      start_at := case when last_s.id is not null and last_s.ended_at = last_s.valid_until then last_s.valid_until else now() end;
      begin s := public._start_session(p_uid, start_at, 'auto'); exception when others then exit; end;
      perform public._close_if_due(s.id); perform public._credit_session(s.id, false);
    end loop;
  end if;
end $$;
create or replace function public.maintain_all_mining() returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0; r record;
begin
  for r in select distinct user_id from public.memberships where status = 'active' and expires_at is not null and expires_at <= now() loop perform public._expire_user_memberships(r.user_id); end loop;
  for r in select p.id from public.profiles p where p.status = 'active' and (p.mining_mode = 'auto' or exists (select 1 from public.mining_sessions ms where ms.user_id = p.id and (ms.status = 'active' or ms.claimed < ms.reward))) limit 1000 loop
    perform public._maintain_user(r.id); n := n + 1; end loop;
  return n;
end $$;
-- old entry points now use the new engine, so nothing can credit a session twice
create or replace function public._settle_session(p_id uuid) returns public.mining_sessions language plpgsql security definer set search_path = public as $$
declare s public.mining_sessions;
begin perform public._close_if_due(p_id); perform public._credit_session(p_id, true); select * into s from public.mining_sessions where id = p_id; return s; end $$;
create or replace function public.settle_expired_mining() returns integer language sql security definer set search_path = public as $$ select public.maintain_all_mining() $$;

-- ===== 8. Member actions =====
create or replace function public.start_mining() returns public.mining_sessions language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); cfg public.mining_config; prof public.profiles;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select * into prof from public.profiles where id = uid;
  if prof.status <> 'active' then raise exception 'account_suspended'; end if;
  select * into cfg from public.mining_config where id = 1;
  if not cfg.enabled then raise exception 'mining_closed'; end if;
  perform public._expire_user_memberships(uid);
  perform public._close_if_due(id) from public.mining_sessions where user_id = uid and status = 'active';
  return public._start_session(uid, now(), prof.mining_mode);
end $$;
create or replace function public.stop_mining() returns public.mining_sessions language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); sid uuid; s public.mining_sessions; en boolean;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select id into sid from public.mining_sessions where user_id = uid and status = 'active';
  if not found then raise exception 'no_active_session'; end if;
  perform public._close_session(sid, now());
  select enabled into en from public.mining_config where id = 1;
  if en then perform public._credit_session(sid, true); end if;
  update public.profiles set mining_mode = 'manual' where id = uid;     -- stopping means you want it stopped
  select * into s from public.mining_sessions where id = sid; return s;
end $$;
create or replace function public.claim_mining() returns numeric language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); en boolean; r record; total numeric := 0;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id = uid and status = 'active') then raise exception 'account_suspended'; end if;
  select enabled into en from public.mining_config where id = 1;
  if not en then raise exception 'mining_closed'; end if;
  perform public._maintain_user(uid);
  for r in select id from public.mining_sessions where user_id = uid and (status = 'active' or claimed < reward) order by started_at loop
    total := total + public._credit_session(r.id, true); end loop;
  if total <= 0 then raise exception 'nothing_to_claim'; end if;
  return total;
end $$;
create or replace function public.set_mining_mode(p_mode text) returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if p_mode not in ('auto','manual') then raise exception 'bad_mode'; end if;
  update public.profiles set mining_mode = p_mode where id = uid;
  update public.mining_sessions set mode = p_mode where user_id = uid and status = 'active';
  perform public._maintain_user(uid);
end $$;

create or replace function public.my_mining() returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); cfg public.mining_config; prof public.profiles; s public.mining_sessions; a record; mem record;
        mult numeric; claimable numeric; boosts jsonb; hp numeric;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  perform public._maintain_user(uid);
  select * into cfg from public.mining_config where id = 1;
  select * into prof from public.profiles where id = uid;
  select pl.name as pname, pl.hash_power as hp, ms.expires_at as exp into mem from public.memberships ms join public.membership_plans pl on pl.id = ms.plan_id where ms.user_id = uid and ms.status = 'active' limit 1;
  select * into s from public.mining_sessions where user_id = uid and status = 'active';
  select 0::numeric as total, 0::numeric as bonus into a;
  if s.id is not null then select * into a from public._session_accrual(s, now()); end if;
  select coalesce(max(multiplier),1) into mult from public.mining_multipliers where user_id = uid and starts_at <= now() and ends_at > now();
  select coalesce(jsonb_agg(jsonb_build_object('multiplier',multiplier,'ends_at',ends_at) order by multiplier desc),'[]'::jsonb) into boosts from public.mining_multipliers where user_id = uid and starts_at <= now() and ends_at > now();
  select coalesce(sum(case when ms.status = 'active' then greatest((select t.total from public._session_accrual(ms, now()) t) - ms.claimed, 0) else greatest(ms.reward - ms.claimed, 0) end),0) into claimable
    from public.mining_sessions ms where ms.user_id = uid and (ms.status = 'active' or ms.claimed < ms.reward);
  hp := coalesce(mem.hp, 0);
  return jsonb_build_object('server_now', now(), 'enabled', cfg.enabled, 'mode', prof.mining_mode, 'plan', coalesce(mem.pname,'Free Cloud'), 'hash_power', hp,
    'rate_per_hp_hour', cfg.reward_per_hp_hour, 'rate_per_second', hp * cfg.reward_per_hp_hour / 3600, 'multiplier_now', mult, 'boosts', boosts,
    'membership_expires_at', mem.exp, 'claimable', claimable,
    'credited_24h', (select coalesce(sum(amount),0) from public.hashcoin_ledger where user_id = uid and kind = 'mining' and created_at > now() - interval '24 hours'),
    'total_mined', (select coalesce(sum(amount),0) from public.hashcoin_ledger where user_id = uid and kind = 'mining'),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'v', v) order by d),'[]'::jsonb) from (select gs::date as d, coalesce((select sum(amount) from public.hashcoin_ledger where user_id = uid and kind = 'mining' and created_at >= gs and created_at < gs + interval '1 day'),0) as v from generate_series((now()::date - 6)::timestamp, now()::date::timestamp, interval '1 day') gs) t),
    'session', case when s.id is null then null else jsonb_build_object('id', s.id, 'started_at', s.started_at, 'valid_until', s.valid_until, 'hash_power', s.hash_power, 'accrued', a.total, 'claimed', s.claimed, 'bonus', a.bonus, 'mode', s.mode, 'rate_per_second', s.hash_power * s.reward_rate / 3600) end);
end $$;

-- Public, read-only schedule for the website (one source: the database)
create or replace function public.membership_schedule() returns table(plan_id smallint, name text, price_usd numeric, duration_days integer, hash_power numeric,
  hsc_per_second numeric, hsc_per_minute numeric, hsc_per_hour numeric, hsc_per_day numeric, hsc_per_day_2x numeric, hsc_per_day_3x numeric)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.price_usd, p.duration_days, p.hash_power, p.hash_power*c.r/3600, p.hash_power*c.r/60, p.hash_power*c.r, p.hash_power*c.r*24, p.hash_power*c.r*48, p.hash_power*c.r*72
  from public.membership_plans p cross join (select reward_per_hp_hour as r from public.mining_config where id = 1) c where p.is_active order by p.sort_order $$;

-- ===== 9. Boosts: admin grants, verified tasks and campaigns. No paid boosts. =====
create or replace function public._grant_boost(p_user uuid, p_mult numeric, p_source text, p_ref text, p_reason text, p_by uuid default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare hrs numeric; i uuid;
begin
  if p_mult not in (2,3) then return null; end if;
  if exists (select 1 from public.mining_multipliers where user_id = p_user and multiplier = p_mult and ends_at > now()) then return null; end if;   -- no accidental repeats
  select value into hrs from public.reward_settings where key = case when p_mult = 3 then 'boost_3x_hours' else 'boost_2x_hours' end;
  insert into public.mining_multipliers(user_id,multiplier,source,source_ref,reason,ends_at,granted_by) values (p_user,p_mult,p_source,p_ref,p_reason, now() + make_interval(secs => (hrs*3600)::int), p_by)
    on conflict do nothing returning id into i;
  if i is not null then perform public._notify(p_user,'mining',p_mult::int||'X mining boost active','Your mining runs at '||p_mult::int||'X for the next '||to_char(round(hrs),'FM990')||' hours.'); end if;
  return i;
end $$;
revoke all on function public._grant_boost(uuid,numeric,text,text,text,uuid) from public, anon, authenticated;

create or replace function public.admin_grant_multiplier(p_user uuid, p_mult numeric, p_reason text) returns uuid language plpgsql security definer set search_path = public as $$
declare i uuid;
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if p_mult not in (2,3) or coalesce(trim(p_reason),'') = '' then raise exception 'mult_and_reason_required'; end if;
  i := public._grant_boost(p_user, p_mult, 'admin', null, trim(p_reason), auth.uid());
  if i is null then raise exception 'already_active'; end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'GRANT_BOOST','mining_multipliers',i::text,jsonb_build_object('user_id',p_user,'multiplier',p_mult,'reason',p_reason));
  return i;
end $$;
create or replace function public.admin_revoke_multiplier(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['admin','super_admin']) then raise exception 'not_authorized'; end if;
  if coalesce(trim(p_reason),'') = '' then raise exception 'reason_required'; end if;
  update public.mining_multipliers set status = 'revoked', revoked_by = auth.uid(), revoked_at = now(), ends_at = greatest(starts_at + interval '1 microsecond', least(ends_at, now())) where id = p_id and ends_at > now();
  if not found then raise exception 'not_found'; end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'REVOKE_BOOST','mining_multipliers',p_id::text,jsonb_build_object('reason',p_reason));
end $$;

-- verified tasks and campaigns can grant a boost: same functions as before, plus the boost
create or replace function public.claim_reward(p_campaign uuid) returns public.reward_claims language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); c public.reward_campaigns; k text; cl public.reward_claims;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  select * into c from public.reward_campaigns where id=p_campaign and is_active and (starts_at is null or starts_at <= now()) and (ends_at is null or ends_at > now());
  if not found then raise exception 'campaign_unavailable'; end if;
  k := case c.period when 'daily' then to_char(now() at time zone 'UTC','YYYY-MM-DD') else 'once' end;
  begin insert into public.reward_claims(user_id,campaign_id,period_key,amount,status) values (uid,c.id,k,c.reward_hsc,case when c.requires_review then 'pending' else 'approved' end) returning * into cl;
  exception when unique_violation then raise exception 'already_claimed'; end;
  if cl.status = 'approved' and cl.amount > 0 then
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (uid,cl.amount,'reward','reward:'||cl.id,c.title) on conflict (reference) do nothing; end if;
  if cl.status = 'approved' and c.boost_multiplier is not null then perform public._grant_boost(uid, c.boost_multiplier, 'campaign', 'claim:'||cl.id, c.title); end if;
  return cl;
end $$;
create or replace function public.admin_review_submission(p_id uuid, p_approve boolean, p_reason text) returns public.task_submissions language plpgsql security definer set search_path = public as $$
declare s public.task_submissions; c public.reward_campaigns;
begin
  if not public.is_staff(array['support','admin','super_admin']) then raise exception 'not_authorized'; end if;
  select * into s from public.task_submissions where id = p_id for update;
  if not found then raise exception 'not_found'; end if;
  if s.status <> 'pending_review' then raise exception 'already_reviewed'; end if;
  select * into c from public.reward_campaigns where id = s.campaign_id;
  if p_approve then
    update public.task_submissions set status='approved', reviewed_by=auth.uid(), reviewed_at=now() where id=p_id returning * into s;
    if c.reward_hsc > 0 then insert into public.hashcoin_ledger(user_id,amount,kind,reference,note) values (s.user_id,c.reward_hsc,'reward','task:'||s.id,c.title) on conflict (reference) do nothing; end if;
    if c.boost_multiplier is not null then perform public._grant_boost(s.user_id, c.boost_multiplier, 'task', 'sub:'||s.id, c.title, auth.uid()); end if;
  else
    if coalesce(trim(p_reason),'') = '' then raise exception 'reason_required'; end if;
    update public.task_submissions set status='rejected', reject_reason=trim(p_reason), reviewed_by=auth.uid(), reviewed_at=now() where id=p_id returning * into s;
  end if;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),case when p_approve then 'APPROVE_TASK' else 'REJECT_TASK' end,'task_submissions',p_id::text,to_jsonb(s));
  return s;
end $$;

-- mining credits arrive often, so only session completion notifies (handled above); skip the per-credit alert
create or replace function public.trg_notify_ledger() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.kind = 'mining' then return new; end if;
  perform public._notify(new.user_id, case new.kind when 'referral' then 'referral' else 'reward' end,
    '+'||trim(to_char(round(new.amount,4),'FM999999990.0099'))||' HSC credited', coalesce(new.note,new.kind));
  return new;
end $$;

-- ===== 10. Permissions =====
revoke all on function public._close_session(uuid,timestamptz), public._close_if_due(uuid), public._credit_session(uuid,boolean), public._start_session(uuid,timestamptz,text),
  public._expire_user_memberships(uuid), public._maintain_user(uuid), public.maintain_all_mining(), public._settle_session(uuid), public.settle_expired_mining(),
  public._boosted_seconds(uuid,timestamptz,timestamptz), public._session_accrual(public.mining_sessions,timestamptz) from public, anon, authenticated;
revoke all on function public.start_mining(), public.stop_mining(), public.claim_mining(), public.set_mining_mode(text), public.my_mining(),
  public.admin_grant_multiplier(uuid,numeric,text), public.admin_revoke_multiplier(uuid,text) from public, anon;
grant execute on function public.start_mining(), public.stop_mining(), public.claim_mining(), public.set_mining_mode(text), public.my_mining(),
  public.admin_grant_multiplier(uuid,numeric,text), public.admin_revoke_multiplier(uuid,text) to authenticated;
grant execute on function public.membership_schedule() to anon, authenticated;

do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname in ('settle-expired-mining','hashmine-maintain');
    perform cron.schedule('hashmine-maintain', '*/2 * * * *', 'select public.maintain_all_mining()');
  else raise notice 'pg_cron is not enabled. Enable it under Database > Extensions so sessions, credits and memberships are kept up to date even when nobody opens the app.'; end if;
end $$;

-- Record that this migration finished.
select public.hc_record_migration('013','013_mining_engine_multipliers.sql');
