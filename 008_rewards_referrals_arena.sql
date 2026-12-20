-- 008_rewards_referrals_arena.sql | Run AFTER 007. Safe to re-run. Does not touch existing data.
-- Nothing is seeded: no campaigns, no competitions, referral rewards OFF. You create real ones when decided.

-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('008');

create or replace function public.display_name(p_name text) returns text language sql immutable as $$
  select coalesce(nullif(trim(split_part(coalesce(p_name,''),' ',1) || ' ' || coalesce(left(nullif(split_part(coalesce(p_name,''),' ',2),''),1) || '.', '')),''),'Member') $$;

-- ===== HashRewards =====
create table if not exists public.reward_campaigns (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('daily_checkin','task','challenge','achievement')),
  title text not null, description text,
  reward_hsc numeric(18,8) not null check (reward_hsc >= 0),
  period text not null default 'once' check (period in ('once','daily')),
  requires_review boolean not null default false,        -- true = an admin approves before HashCoin is credited
  is_active boolean not null default false,
  starts_at timestamptz, ends_at timestamptz, created_at timestamptz not null default now());
create table if not exists public.reward_claims (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  campaign_id uuid not null references public.reward_campaigns(id),
  period_key text not null, amount numeric(18,8) not null check (amount >= 0),
  status text not null default 'approved' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  unique (user_id, campaign_id, period_key));                -- duplicate-claim protection
create index if not exists reward_claims_user_idx on public.reward_claims(user_id, created_at desc);

create or replace function public.claim_reward(p_campaign uuid) returns public.reward_claims
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); c public.reward_campaigns; k text; cl public.reward_claims;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  select * into c from public.reward_campaigns where id=p_campaign and is_active
    and (starts_at is null or starts_at <= now()) and (ends_at is null or ends_at > now());
  if not found then raise exception 'campaign_unavailable'; end if;
  k := case c.period when 'daily' then to_char(now() at time zone 'UTC','YYYY-MM-DD') else 'once' end;
  begin
    insert into public.reward_claims(user_id,campaign_id,period_key,amount,status)
    values (uid,c.id,k,c.reward_hsc,case when c.requires_review then 'pending' else 'approved' end) returning * into cl;
  exception when unique_violation then raise exception 'already_claimed'; end;
  if cl.status='approved' and cl.amount > 0 then
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,note)
    values (uid,cl.amount,'reward','reward:'||cl.id,c.title) on conflict (reference) do nothing;
  end if;
  return cl;
end $$;

-- ===== HashConnect =====
create table if not exists public.referral_config (
  id smallint primary key check (id = 1), enabled boolean not null default false,
  reward_hsc numeric(18,8) not null default 0 check (reward_hsc >= 0), updated_at timestamptz not null default now());
insert into public.referral_config(id) values (1) on conflict (id) do nothing;
create table if not exists public.referral_rewards (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references public.profiles(id), referred_id uuid not null unique references public.profiles(id),
  amount numeric(18,8) not null check (amount > 0), created_at timestamptz not null default now());

-- A referral reward is paid once, only when the invited member has a verified email and completes a
-- mining session that actually earned HashCoin. Sign-ups alone never earn anything.
create or replace function public.referral_after_session() returns trigger
language plpgsql security definer set search_path = public as $$
declare cfg public.referral_config; ref uuid;
begin
  if new.status='completed' and old.status='active' and new.reward > 0 then
    select * into cfg from public.referral_config where id=1;
    if cfg.enabled and cfg.reward_hsc > 0 then
      select referred_by into ref from public.profiles where id=new.user_id;
      if ref is not null and ref <> new.user_id
         and exists (select 1 from auth.users where id=new.user_id and email_confirmed_at is not null)
         and exists (select 1 from public.profiles where id=ref and status='active') then
        insert into public.referral_rewards(referrer_id,referred_id,amount) values (ref,new.user_id,cfg.reward_hsc) on conflict (referred_id) do nothing;
        if found then
          insert into public.hashcoin_ledger(user_id,amount,kind,reference,note)
          values (ref,cfg.reward_hsc,'referral','referral:'||new.user_id,'Referral reward') on conflict (reference) do nothing;
        end if;
      end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists mining_referral on public.mining_sessions;
create trigger mining_referral after update on public.mining_sessions for each row execute function public.referral_after_session();

create or replace function public.my_referrals() returns table(name text, joined_at timestamptz, qualified boolean, reward numeric)
language sql stable security definer set search_path = public as $$
  select public.display_name(p.full_name), p.created_at, rr.id is not null, coalesce(rr.amount,0)::numeric
  from public.profiles p left join public.referral_rewards rr on rr.referred_id=p.id
  where p.referred_by = auth.uid() order by p.created_at desc limit 100 $$;

-- ===== HashArena =====
create table if not exists public.competitions (
  id uuid primary key default gen_random_uuid(), title text not null, description text, rules text,
  metric text not null default 'hashcoin_mined' check (metric in ('hashcoin_mined','mining_hours')),
  starts_at timestamptz not null, ends_at timestamptz not null, prize_text text,
  is_published boolean not null default false, created_at timestamptz not null default now(), check (ends_at > starts_at));
create table if not exists public.competition_entries (
  competition_id uuid not null references public.competitions(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  joined_at timestamptz not null default now(), primary key (competition_id, user_id));

create or replace function public.join_competition(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); c public.competitions;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  select * into c from public.competitions where id=p_id and is_published and ends_at > now();
  if not found then raise exception 'competition_unavailable'; end if;
  begin insert into public.competition_entries(competition_id,user_id) values (p_id,uid);
  exception when unique_violation then raise exception 'already_joined'; end;
end $$;

create or replace function public.competition_leaderboard(p_id uuid) returns table(rank bigint, name text, score numeric, is_me boolean)
language sql stable security definer set search_path = public as $$
  select dense_rank() over (order by t.score desc)::bigint, t.nm, round(t.score,4), t.user_id = auth.uid()
  from (
    select e.user_id, public.display_name(p.full_name) as nm,
      case when c.metric='hashcoin_mined' then coalesce(sum(ms.reward),0)
           else coalesce(sum(extract(epoch from (ms.ended_at - ms.started_at))),0)/3600 end as score
    from public.competition_entries e
    join public.competitions c on c.id=e.competition_id and c.is_published
    join public.profiles p on p.id=e.user_id
    left join public.mining_sessions ms on ms.user_id=e.user_id and ms.status='completed'
         and ms.started_at >= e.joined_at and ms.ended_at >= c.starts_at and ms.ended_at <= c.ends_at
    where e.competition_id = p_id group by e.user_id, p.full_name, c.metric
  ) t order by 1, 2 limit 100 $$;

-- ===== Security =====
alter table public.reward_campaigns enable row level security; alter table public.reward_claims enable row level security;
alter table public.referral_config enable row level security; alter table public.referral_rewards enable row level security;
alter table public.competitions enable row level security; alter table public.competition_entries enable row level security;
drop policy if exists rc_read on public.reward_campaigns; create policy rc_read on public.reward_campaigns for select to authenticated using (is_active);
drop policy if exists cl_own on public.reward_claims; create policy cl_own on public.reward_claims for select to authenticated using (user_id = auth.uid());
drop policy if exists rcfg_read on public.referral_config; create policy rcfg_read on public.referral_config for select to authenticated using (true);
drop policy if exists rr_own on public.referral_rewards; create policy rr_own on public.referral_rewards for select to authenticated using (referrer_id = auth.uid());
drop policy if exists comp_read on public.competitions; create policy comp_read on public.competitions for select to authenticated using (is_published);
drop policy if exists ent_own on public.competition_entries; create policy ent_own on public.competition_entries for select to authenticated using (user_id = auth.uid());
revoke all on public.reward_campaigns, public.reward_claims, public.referral_config, public.referral_rewards, public.competitions, public.competition_entries from anon, authenticated;
grant select on public.reward_campaigns, public.reward_claims, public.referral_config, public.referral_rewards, public.competitions, public.competition_entries to authenticated;
revoke all on function public.claim_reward(uuid), public.my_referrals(), public.join_competition(uuid), public.competition_leaderboard(uuid) from public, anon;
grant execute on function public.claim_reward(uuid), public.my_referrals(), public.join_competition(uuid), public.competition_leaderboard(uuid) to authenticated;
revoke all on function public.referral_after_session() from public, anon, authenticated;

do $$ declare t text; begin
  foreach t in array array['reward_campaigns','referral_config','competitions'] loop
    execute format('drop trigger if exists audit_%1$s on public.%1$I', t);
    execute format('create trigger audit_%1$s after insert or update or delete on public.%1$I for each row execute function public.log_config_change()', t);
  end loop; end $$;

-- Record that this migration finished.
select public.hc_record_migration('008','008_rewards_referrals_arena.sql');
