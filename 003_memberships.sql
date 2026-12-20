-- 003_memberships.sql  | Run AFTER 001 and 002. Safe to re-run. Does not delete data.
-- Creates membership plans and each user's membership. Every user gets Free Cloud automatically.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('003');

create table if not exists public.membership_plans (
  id smallint primary key, name text not null unique,
  price_usd numeric(10,2) not null check (price_usd >= 0),
  hash_power numeric(12,4) not null default 0 check (hash_power >= 0),
  sort_order smallint not null default 0, is_active boolean not null default true,
  created_at timestamptz not null default now());
-- NOTE: hash_power values below are PLACEHOLDERS awaiting your approval. Edit them in Table Editor any time.
insert into public.membership_plans (id,name,price_usd,hash_power,sort_order) values
 (1,'Free Cloud',0,1,1),(2,'Starter Cloud',5,2,2),(3,'Bronze Cloud',15,4,3),
 (4,'Silver Cloud',30,8,4),(5,'Gold Cloud',60,16,5),(6,'Diamond Cloud',100,32,6)
on conflict (id) do nothing;

create table if not exists public.memberships (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  plan_id smallint not null references public.membership_plans(id),
  status text not null default 'active' check (status in ('active','expired','cancelled')),
  started_at timestamptz not null default now(), expires_at timestamptz,
  created_at timestamptz not null default now());
create unique index if not exists one_active_membership on public.memberships(user_id) where status='active';
create index if not exists memberships_user_idx on public.memberships(user_id);

alter table public.membership_plans enable row level security;
alter table public.memberships enable row level security;
drop policy if exists plans_read on public.membership_plans;
create policy plans_read on public.membership_plans for select to anon, authenticated using (is_active);
drop policy if exists memberships_own on public.memberships;
create policy memberships_own on public.memberships for select to authenticated using (user_id = auth.uid());
revoke all on public.membership_plans, public.memberships from anon, authenticated;
grant select on public.membership_plans to anon, authenticated;
grant select on public.memberships to authenticated;

create or replace function public.give_free_membership() returns trigger
language plpgsql security definer set search_path = public as $$
begin insert into public.memberships(user_id,plan_id) values (new.id,1) on conflict do nothing; return new; end $$;
drop trigger if exists profile_free_membership on public.profiles;
create trigger profile_free_membership after insert on public.profiles for each row execute function public.give_free_membership();
-- Backfill: existing users without a membership get Free Cloud.
insert into public.memberships(user_id,plan_id)
select p.id,1 from public.profiles p where not exists (select 1 from public.memberships m where m.user_id=p.id and m.status='active');

create or replace function public.my_referral_count() returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.profiles where referred_by = auth.uid() $$;
revoke all on function public.my_referral_count() from public, anon; grant execute on function public.my_referral_count() to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('003','003_memberships.sql');
