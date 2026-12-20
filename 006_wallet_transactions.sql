-- 006_wallet_transactions.sql | Run AFTER 005. Safe to re-run. Does not touch existing data.
-- Cash accounting, separate from HashCoin. Cash can ONLY enter a user's account from a funded pool.
-- Everything ships at zero and closed: no pools, no cash entries, withdrawals disabled.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('006');

create table if not exists public.funding_pools (
  id uuid primary key default gen_random_uuid(), name text not null,
  source text not null check (source in ('mining_proceeds','business_revenue','sponsor','promotional')),
  funded_usd numeric(14,2) not null default 0 check (funded_usd >= 0),   -- set only after funds are verified
  status text not null default 'active' check (status in ('active','closed')),
  created_at timestamptz not null default now());

create table if not exists public.withdrawal_config (
  id smallint primary key check (id = 1), enabled boolean not null default false,
  min_amount_usd numeric(14,2) not null default 0 check (min_amount_usd >= 0), updated_at timestamptz not null default now());
insert into public.withdrawal_config(id) values (1) on conflict (id) do nothing;

create table if not exists public.withdrawals (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete restrict,
  amount numeric(14,2) not null check (amount > 0), method text not null default 'bank' check (method = 'bank'),
  bank_name text not null, account_number text not null check (account_number ~ '^[0-9]{10}$'), account_name text not null,
  status text not null default 'requested' check (status in ('requested','approved','processing','completed','failed','rejected','cancelled')),
  reference text not null unique, provider_reference text, failure_reason text,
  requested_at timestamptz not null default now(), updated_at timestamptz not null default now(), completed_at timestamptz);
create index if not exists withdrawals_user_idx on public.withdrawals(user_id, requested_at desc);

create table if not exists public.cash_ledger (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete restrict,
  account text not null check (account in ('pending','available','held','paid')),
  amount numeric(14,2) not null check (amount <> 0),
  source text not null check (source in ('mining_proceeds','business_revenue','sponsor','promotional','withdrawal','adjustment')),
  pool_id uuid references public.funding_pools(id), withdrawal_id uuid references public.withdrawals(id),
  reference text not null unique, note text, created_at timestamptz not null default now(),
  constraint funded_source_needs_pool check (source not in ('mining_proceeds','business_revenue','sponsor','promotional') or pool_id is not null));
create index if not exists cash_ledger_user_idx on public.cash_ledger(user_id, created_at desc);

drop trigger if exists cash_ledger_no_update on public.cash_ledger;
create trigger cash_ledger_no_update before update or delete on public.cash_ledger for each row execute function public.block_ledger_changes();
drop trigger if exists cash_ledger_no_truncate on public.cash_ledger;
create trigger cash_ledger_no_truncate before truncate on public.cash_ledger for each statement execute function public.block_ledger_changes();

alter table public.funding_pools enable row level security; alter table public.withdrawal_config enable row level security;
alter table public.withdrawals enable row level security; alter table public.cash_ledger enable row level security;
drop policy if exists wc_read on public.withdrawal_config; create policy wc_read on public.withdrawal_config for select to authenticated using (true);
drop policy if exists wd_own on public.withdrawals; create policy wd_own on public.withdrawals for select to authenticated using (user_id = auth.uid());
drop policy if exists cash_own on public.cash_ledger; create policy cash_own on public.cash_ledger for select to authenticated using (user_id = auth.uid());
revoke all on public.funding_pools, public.withdrawal_config, public.withdrawals, public.cash_ledger from anon, authenticated;
grant select on public.withdrawal_config, public.withdrawals, public.cash_ledger to authenticated;

create or replace view public.cash_balances with (security_invoker = true) as select
  coalesce(sum(amount) filter (where account='pending'),0)::numeric(14,2) as pending,
  coalesce(sum(amount) filter (where account='available'),0)::numeric(14,2) as available,
  coalesce(sum(amount) filter (where account='held'),0)::numeric(14,2) as held,
  coalesce(sum(amount) filter (where account='paid'),0)::numeric(14,2) as paid from public.cash_ledger;
grant select on public.cash_balances to authenticated;

-- Moves money from "available" to "held" and records the request. The server checks every rule.
create or replace function public.request_withdrawal(p_amount numeric, p_bank_name text, p_account_number text, p_account_name text)
returns public.withdrawals language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); cfg public.withdrawal_config; av numeric; w public.withdrawals; amt numeric(14,2) := round(p_amount,2);
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  perform 1 from public.profiles where id=uid and status='active' for update;
  if not found then raise exception 'account_suspended'; end if;
  select * into cfg from public.withdrawal_config where id=1;
  if not cfg.enabled then raise exception 'withdrawals_closed'; end if;
  if amt is null or amt <= 0 or amt < cfg.min_amount_usd then raise exception 'below_minimum'; end if;
  if coalesce(trim(p_bank_name),'')='' or coalesce(trim(p_account_name),'')='' or coalesce(p_account_number,'') !~ '^[0-9]{10}$' then raise exception 'invalid_bank_details'; end if;
  select coalesce(sum(amount),0) into av from public.cash_ledger where user_id=uid and account='available';
  if av < amt then raise exception 'insufficient_funds'; end if;
  insert into public.withdrawals(user_id,amount,bank_name,account_number,account_name,reference)
  values (uid,amt,trim(p_bank_name),p_account_number,trim(p_account_name),'WD-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12))) returning * into w;
  insert into public.cash_ledger(user_id,account,amount,source,reference,withdrawal_id,note) values
   (uid,'available',-amt,'withdrawal','wd:'||w.id||':out',w.id,'Withdrawal hold'),
   (uid,'held',amt,'withdrawal','wd:'||w.id||':in',w.id,'Withdrawal hold');
  return w;
end $$;
revoke all on function public.request_withdrawal(numeric,text,text,text) from public, anon;
grant execute on function public.request_withdrawal(numeric,text,text,text) to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('006','006_wallet_transactions.sql');
