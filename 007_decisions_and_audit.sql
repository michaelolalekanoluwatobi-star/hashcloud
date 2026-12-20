-- 007_decisions_and_audit.sql | Run AFTER 006. Safe to re-run.
-- Applies your decisions: 0.01 HSC/HP/hour, 24h auto-ended sessions, $25 minimum, KYC before first withdrawal,
-- six withdrawal statuses, provider-quoted USD->NGN conversion, configurable currencies, and a config audit trail.
-- Mining stays CLOSED (enabled=false) until you approve HashPower values and switch it on.

-- ===== Audit log (append-only, no user access) =====
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('007');

create table if not exists public.audit_logs (
  id bigint generated always as identity primary key, actor_id uuid, action text not null, table_name text not null,
  row_pk text, old_data jsonb, new_data jsonb, created_at timestamptz not null default now());
drop trigger if exists audit_no_change on public.audit_logs;
create trigger audit_no_change before update or delete on public.audit_logs for each row execute function public.block_ledger_changes();
alter table public.audit_logs enable row level security; revoke all on public.audit_logs from anon, authenticated;
create or replace function public.log_config_change() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.audit_logs(actor_id,action,table_name,row_pk,old_data,new_data)
  values (auth.uid(),tg_op,tg_table_name,coalesce(to_jsonb(new)->>'id',to_jsonb(old)->>'id'),
          case when tg_op<>'INSERT' then to_jsonb(old) end, case when tg_op<>'DELETE' then to_jsonb(new) end);
  return coalesce(new,old);
end $$;

-- ===== Currencies and provider FX quotes (nothing hardcoded) =====
create table if not exists public.supported_currencies (code text primary key, name text not null, enabled boolean not null default false);
insert into public.supported_currencies(code,name,enabled) values ('NGN','Nigerian Naira',true) on conflict (code) do nothing;
create table if not exists public.fx_quotes (
  id uuid primary key default gen_random_uuid(),
  base_currency text not null default 'USD' check (base_currency = 'USD'),
  quote_currency text not null references public.supported_currencies(code),
  rate numeric(18,6) not null check (rate > 0), fee_quote numeric(14,2) not null default 0 check (fee_quote >= 0),
  provider text not null, fetched_at timestamptz not null default now(), expires_at timestamptz not null);
create index if not exists fx_quotes_latest_idx on public.fx_quotes(quote_currency, fetched_at desc);
alter table public.supported_currencies enable row level security; alter table public.fx_quotes enable row level security;
drop policy if exists cur_read on public.supported_currencies; create policy cur_read on public.supported_currencies for select to authenticated using (true);
drop policy if exists fx_read on public.fx_quotes; create policy fx_read on public.fx_quotes for select to authenticated using (true);
revoke all on public.supported_currencies, public.fx_quotes from anon, authenticated;
grant select on public.supported_currencies, public.fx_quotes to authenticated;   -- quotes are written only by trusted server code

-- ===== KYC status (users cannot edit it; only trusted server code can) =====
alter table public.profiles add column if not exists kyc_status text not null default 'not_started' check (kyc_status in ('not_started','pending','verified','rejected'));

-- ===== Settings from your decisions (only replaces untouched defaults) =====
update public.mining_config set reward_per_hp_hour = 0.01 where id=1 and reward_per_hp_hour = 0;
update public.mining_config set max_session_hours = 24 where id=1;
update public.withdrawal_config set min_amount_usd = 25 where id=1 and min_amount_usd = 0;

-- ===== Withdrawals: six statuses, FX snapshot, duplicate-payout protection =====
alter table public.withdrawals drop constraint if exists withdrawals_status_check;
update public.withdrawals set status = case status when 'requested' then 'pending' when 'completed' then 'paid' when 'failed' then 'rejected' when 'cancelled' then 'rejected' else status end;
alter table public.withdrawals add constraint withdrawals_status_check check (status in ('pending','under_review','approved','processing','paid','rejected'));
alter table public.withdrawals alter column status set default 'pending';
alter table public.withdrawals add column if not exists payout_currency text not null default 'NGN' references public.supported_currencies(code);
alter table public.withdrawals add column if not exists fx_quote_id uuid references public.fx_quotes(id);
alter table public.withdrawals add column if not exists fx_rate numeric(18,6), add column if not exists fee_amount numeric(14,2), add column if not exists payout_amount numeric(14,2);
alter table public.withdrawals add column if not exists settled_amount numeric(14,2), add column if not exists settled_rate numeric(18,6);
alter table public.withdrawals add column if not exists reviewed_by uuid references public.profiles(id), add column if not exists reviewed_at timestamptz;
create unique index if not exists withdrawals_provider_ref_uq on public.withdrawals(provider_reference) where provider_reference is not null;

drop function if exists public.request_withdrawal(numeric,text,text,text);
create or replace function public.request_withdrawal(p_amount numeric, p_bank_name text, p_account_number text, p_account_name text, p_quote_id uuid)
returns public.withdrawals language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); cfg public.withdrawal_config; av numeric; w public.withdrawals; q public.fx_quotes;
        amt numeric(14,2) := round(p_amount,2); payout numeric(14,2);
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  perform 1 from public.profiles where id=uid and status='active' for update;
  if not found then raise exception 'account_suspended'; end if;
  select * into cfg from public.withdrawal_config where id=1;
  if not cfg.enabled then raise exception 'withdrawals_closed'; end if;
  if amt is null or amt <= 0 or amt < cfg.min_amount_usd then raise exception 'below_minimum'; end if;
  if not exists (select 1 from public.withdrawals where user_id=uid and status='paid')
     and (select kyc_status from public.profiles where id=uid) <> 'verified' then raise exception 'kyc_required'; end if;
  if coalesce(trim(p_bank_name),'')='' or coalesce(trim(p_account_name),'')='' or coalesce(p_account_number,'') !~ '^[0-9]{10}$' then raise exception 'invalid_bank_details'; end if;
  select * into q from public.fx_quotes where id=p_quote_id and expires_at>now();
  if not found then raise exception 'quote_expired'; end if;
  payout := round(amt*q.rate - q.fee_quote, 2);
  if payout <= 0 then raise exception 'below_minimum'; end if;
  select coalesce(sum(amount),0) into av from public.cash_ledger where user_id=uid and account='available';   -- pending is never counted
  if av < amt then raise exception 'insufficient_funds'; end if;
  insert into public.withdrawals(user_id,amount,bank_name,account_number,account_name,reference,payout_currency,fx_quote_id,fx_rate,fee_amount,payout_amount)
  values (uid,amt,trim(p_bank_name),p_account_number,trim(p_account_name),'WD-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12)),q.quote_currency,q.id,q.rate,q.fee_quote,payout) returning * into w;
  insert into public.cash_ledger(user_id,account,amount,source,reference,withdrawal_id,note) values
   (uid,'available',-amt,'withdrawal','wd:'||w.id||':out',w.id,'Withdrawal hold'),(uid,'held',amt,'withdrawal','wd:'||w.id||':in',w.id,'Withdrawal hold');
  return w;
end $$;
revoke all on function public.request_withdrawal(numeric,text,text,text,uuid) from public, anon;
grant execute on function public.request_withdrawal(numeric,text,text,text,uuid) to authenticated;

-- ===== Mining: sessions end automatically at the limit; backend decides the eligible duration =====
create or replace function public._settle_session(p_id uuid) returns public.mining_sessions
language plpgsql security definer set search_path = public as $$
declare s public.mining_sessions; endt timestamptz; secs numeric; r numeric;
begin
  select * into s from public.mining_sessions where id=p_id and status='active' for update;
  if not found then select * into s from public.mining_sessions where id=p_id; return s; end if;
  endt := least(now(), s.started_at + make_interval(secs => s.max_seconds));
  secs := extract(epoch from (endt - s.started_at));
  r := round(s.hash_power * s.reward_rate * secs / 3600, 8);
  update public.mining_sessions set status='completed', reward=r, ended_at=endt where id=s.id returning * into s;
  if r > 0 then
    insert into public.hashcoin_ledger(user_id,amount,kind,reference,session_id,note)
    values (s.user_id,r,'mining','mining:'||s.id,s.id,'HashMine session') on conflict (reference) do nothing;
  end if;
  return s;
end $$;
revoke all on function public._settle_session(uuid) from public, anon, authenticated;

create or replace function public.stop_mining() returns public.mining_sessions
language plpgsql security definer set search_path = public as $$
declare sid uuid; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select id into sid from public.mining_sessions where user_id=uid and status='active';
  if not found then raise exception 'no_active_session'; end if;
  return public._settle_session(sid);
end $$;
revoke all on function public.stop_mining() from public, anon; grant execute on function public.stop_mining() to authenticated;

create or replace function public.start_mining() returns public.mining_sessions
language plpgsql security definer set search_path = public as $$
declare cfg public.mining_config; hp numeric; s public.mining_sessions; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  perform public._settle_session(id) from public.mining_sessions where user_id=uid and status='active' and now() >= started_at + make_interval(secs => max_seconds);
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

-- Closes expired sessions for everyone even if nobody opens the app (called by a schedule, not by users).
create or replace function public.settle_expired_mining() returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0; r record;
begin
  for r in select id from public.mining_sessions where status='active' and now() >= started_at + make_interval(secs => max_seconds) loop
    perform public._settle_session(r.id); n := n + 1;
  end loop; return n;
end $$;
revoke all on function public.settle_expired_mining() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_extension where extname='pg_cron') then
    perform cron.schedule('settle-expired-mining','*/5 * * * *','select public.settle_expired_mining()');
  else raise notice 'pg_cron is not enabled: enable it under Database > Extensions to auto-close sessions on a schedule.'; end if;
end $$;

-- ===== Audit triggers on every adjustable setting (installed last so the updates above are also logged) =====
do $$ declare t text; begin
  foreach t in array array['mining_config','withdrawal_config','membership_plans','supported_currencies'] loop
    execute format('drop trigger if exists audit_%1$s on public.%1$I', t);
    execute format('create trigger audit_%1$s after insert or update or delete on public.%1$I for each row execute function public.log_config_change()', t);
  end loop; end $$;

-- Record that this migration finished.
select public.hc_record_migration('007','007_decisions_and_audit.sql');
