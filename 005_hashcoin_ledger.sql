-- 005_hashcoin_ledger.sql | Run AFTER 004. Safe to re-run.
-- Append-only HashCoin ledger. Rows can never be edited or deleted; corrections are new reversing rows.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('005');

create table if not exists public.hashcoin_ledger (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete restrict,
  amount numeric(18,8) not null check (amount <> 0),
  kind text not null check (kind in ('mining','reward','referral','adjustment')),
  reference text not null unique,           -- duplicate protection: one credit per reference
  session_id uuid references public.mining_sessions(id),
  note text, created_at timestamptz not null default now());
create index if not exists ledger_user_idx on public.hashcoin_ledger(user_id, created_at desc);

create or replace function public.block_ledger_changes() returns trigger language plpgsql as $$
begin raise exception 'ledger_is_append_only'; end $$;
drop trigger if exists ledger_no_update on public.hashcoin_ledger;
create trigger ledger_no_update before update or delete on public.hashcoin_ledger for each row execute function public.block_ledger_changes();
drop trigger if exists ledger_no_truncate on public.hashcoin_ledger;
create trigger ledger_no_truncate before truncate on public.hashcoin_ledger for each statement execute function public.block_ledger_changes();

alter table public.hashcoin_ledger enable row level security;
drop policy if exists ledger_own on public.hashcoin_ledger;
create policy ledger_own on public.hashcoin_ledger for select to authenticated using (user_id = auth.uid());
revoke all on public.hashcoin_ledger from anon, authenticated;
grant select on public.hashcoin_ledger to authenticated;

create or replace view public.my_balance with (security_invoker = true) as
  select coalesce(sum(amount),0)::numeric(18,8) as balance from public.hashcoin_ledger;
grant select on public.my_balance to authenticated;

-- Ends the caller's session, caps it at the maximum length, and credits the ledger exactly once.
create or replace function public.stop_mining() returns public.mining_sessions
language plpgsql security definer set search_path = public as $$
declare s public.mining_sessions; secs numeric; r numeric; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select * into s from public.mining_sessions where user_id=uid and status='active' for update;
  if not found then raise exception 'no_active_session'; end if;
  secs := least(extract(epoch from (now()-s.started_at)), s.max_seconds);
  r := round(s.hash_power * s.reward_rate * secs / 3600, 8);
  update public.mining_sessions set status='completed', reward=r,
    ended_at = least(now(), s.started_at + make_interval(secs => s.max_seconds)) where id=s.id returning * into s;
  if r > 0 then
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,session_id,note)
    values (uid,r,'mining','mining:'||s.id,s.id,'HashMine session') on conflict (reference) do nothing;
  end if;
  return s;
end $$;
revoke all on function public.stop_mining() from public, anon; grant execute on function public.stop_mining() to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('005','005_hashcoin_ledger.sql');
