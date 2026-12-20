-- 004_hashmine_tables.sql | Run AFTER 003. Safe to re-run.
-- Mining rules live in the database. Mining stays CLOSED (enabled=false, rate=0) until YOU set real values.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('004');

create table if not exists public.mining_config (
  id smallint primary key check (id = 1),
  enabled boolean not null default false,
  reward_per_hp_hour numeric(18,8) not null default 0 check (reward_per_hp_hour >= 0),
  max_session_hours numeric(6,2) not null default 24 check (max_session_hours > 0),
  updated_at timestamptz not null default now());
insert into public.mining_config(id) values (1) on conflict (id) do nothing;

create table if not exists public.mining_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  hash_power numeric(12,4) not null check (hash_power >= 0),
  reward_rate numeric(18,8) not null check (reward_rate >= 0),
  max_seconds integer not null check (max_seconds > 0),
  started_at timestamptz not null default now(), ended_at timestamptz,
  status text not null default 'active' check (status in ('active','completed')),
  reward numeric(18,8) not null default 0 check (reward >= 0),
  created_at timestamptz not null default now());
create unique index if not exists one_active_session on public.mining_sessions(user_id) where status='active';
create index if not exists mining_sessions_user_idx on public.mining_sessions(user_id, started_at desc);

alter table public.mining_config enable row level security;
alter table public.mining_sessions enable row level security;
drop policy if exists config_read on public.mining_config;
create policy config_read on public.mining_config for select to authenticated using (true);
drop policy if exists sessions_own on public.mining_sessions;
create policy sessions_own on public.mining_sessions for select to authenticated using (user_id = auth.uid());
revoke all on public.mining_config, public.mining_sessions from anon, authenticated;
grant select on public.mining_config, public.mining_sessions to authenticated;

create or replace function public.server_time() returns timestamptz language sql stable as $$ select now() $$;
grant execute on function public.server_time() to authenticated;

-- Starts a session. All rules and timestamps come from the server, never the browser.
create or replace function public.start_mining() returns public.mining_sessions
language plpgsql security definer set search_path = public as $$
declare cfg public.mining_config; hp numeric; s public.mining_sessions; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  select * into cfg from public.mining_config where id=1;
  if not cfg.enabled then raise exception 'mining_closed'; end if;
  select pl.hash_power into hp from public.memberships m join public.membership_plans pl on pl.id=m.plan_id
    where m.user_id=uid and m.status='active' and (m.expires_at is null or m.expires_at>now());
  if hp is null then raise exception 'no_membership'; end if;
  begin
    insert into public.mining_sessions(user_id,hash_power,reward_rate,max_seconds)
    values (uid,hp,cfg.reward_per_hp_hour,(cfg.max_session_hours*3600)::int) returning * into s;
  exception when unique_violation then raise exception 'already_active'; end;
  return s;
end $$;
revoke all on function public.start_mining() from public, anon; grant execute on function public.start_mining() to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('004','004_hashmine_tables.sql');
