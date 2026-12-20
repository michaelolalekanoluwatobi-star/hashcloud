-- 002_user_profiles.sql
-- Purpose: one profile per user, created automatically at sign-up, with a unique referral code.
-- Safe to re-run. Does not delete or overwrite existing profiles.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('002');

create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  email         text not null,
  full_name     text not null default '',
  referral_code text not null unique,
  referred_by   uuid references public.profiles(id) on delete set null,
  role          public.app_role not null default 'member',
  status        public.account_status not null default 'active',
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  constraint referral_not_self check (referred_by is null or referred_by <> id)
);
create index if not exists profiles_referred_by_idx on public.profiles(referred_by);

drop trigger if exists profiles_updated_at on public.profiles;
create trigger profiles_updated_at before update on public.profiles
  for each row execute function public.set_updated_at();

-- Row Level Security: users see and edit only their own profile.
alter table public.profiles enable row level security;
drop policy if exists "profiles_select_own" on public.profiles;
create policy "profiles_select_own" on public.profiles for select to authenticated using (id = auth.uid());
drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_update_own" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- Users may change ONLY their name. Role, status and referral fields can never be edited from the browser.
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant update (full_name) on public.profiles to authenticated;

-- Creates the profile when someone signs up (runs with elevated rights inside the database).
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare code text; ref_id uuid; given text := upper(coalesce(new.raw_user_meta_data->>'referral_code',''));
begin
  loop
    code := upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
    exit when not exists (select 1 from public.profiles where referral_code = code);
  end loop;
  if given <> '' then select id into ref_id from public.profiles where referral_code = given; end if;
  insert into public.profiles(id,email,full_name,referral_code,referred_by)
  values (new.id,new.email,coalesce(new.raw_user_meta_data->>'full_name',''),code,ref_id)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Record that this migration finished.
select public.hc_record_migration('002','002_user_profiles.sql');
