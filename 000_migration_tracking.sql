-- 000_migration_tracking.sql | RUN THIS FIRST, before every other migration. Safe to re-run. Changes no member data.
-- Purpose: keeps a record of which migrations are applied, makes each later migration STOP with a clear message if an
-- earlier one is missing, and recognises migrations you already applied before this tracker existed.

create table if not exists public.schema_migrations (
  version text primary key, filename text not null, applied_at timestamptz not null default now(), note text);
alter table public.schema_migrations enable row level security;
revoke all on public.schema_migrations from anon, authenticated;     -- visible to you in the SQL editor only

create or replace function public.hc_migration_catalog() returns table(version text, filename text) language sql immutable as $$
  select * from (values
    ('001','001_initial_schema.sql'),
    ('002','002_user_profiles.sql'),
    ('003','003_memberships.sql'),
    ('004','004_hashmine_tables.sql'),
    ('005','005_hashcoin_ledger.sql'),
    ('006','006_wallet_transactions.sql'),
    ('007','007_decisions_and_audit.sql'),
    ('008','008_rewards_referrals_arena.sql'),
    ('009','009_reward_rules_fraud_prizes.sql'),
    ('010','010_payments_memberships.sql'),
    ('011','011_admin_kyc_notifications.sql'),
    ('012','012_usd_pricing_disable_naira.sql'),
    ('013','013_mining_engine_multipliers.sql'),
    ('014','014_kyc_support_settings_security.sql'),
    ('015','015_crypto_wallet_management.sql'),
    ('016','016_purchase_orders.sql'),
    ('017','017_hsc_value_ceiling_boosts_redemption.sql'),
    ('018','018_p2p_traders.sql'),
    ('019','019_verification_and_account.sql')
  ) v(version, filename) $$;

-- Every migration starts with this call. If an earlier migration is missing, it stops with a message naming it.
create or replace function public.hc_require_migration(p_version text) returns void language plpgsql as $$
declare missing text;
begin
  select string_agg(c.version || ' (' || c.filename || ')', ', ' order by c.version) into missing
  from public.hc_migration_catalog() c
  where c.version < p_version and not exists (select 1 from public.schema_migrations m where m.version = c.version);
  if missing is not null then
    raise exception 'STOP: migration % cannot run yet. These earlier migrations are not applied: %. Run them first, in order.', p_version, missing;
  end if;
end $$;

-- Every migration ends with this call.
create or replace function public.hc_record_migration(p_version text, p_filename text) returns void language sql as $$
  insert into public.schema_migrations(version, filename) values (p_version, p_filename)
  on conflict (version) do update set filename = excluded.filename, applied_at = now() $$;

-- Looks for the key objects each migration creates and records the ones that are already in your database.
-- (A script that fails is rolled back as a whole, so a migration whose key objects exist was applied completely.)
create or replace function public.hc_detect_applied() returns integer language plpgsql as $$
declare r record; ok boolean; n integer := 0;
begin
  for r in select * from (values
    ('001', $c$select to_regtype('public.app_role') is not null and to_regtype('public.account_status') is not null and to_regprocedure('public.set_updated_at()') is not null$c$),
    ('002', $c$select to_regclass('public.profiles') is not null and to_regprocedure('public.handle_new_user()') is not null and exists (select 1 from pg_trigger where tgname = 'on_auth_user_created')$c$),
    ('003', $c$select to_regclass('public.membership_plans') is not null and to_regclass('public.memberships') is not null and to_regprocedure('public.my_referral_count()') is not null$c$),
    ('004', $c$select to_regclass('public.mining_config') is not null and to_regclass('public.mining_sessions') is not null and to_regprocedure('public.server_time()') is not null$c$),
    ('005', $c$select to_regclass('public.hashcoin_ledger') is not null and to_regprocedure('public.block_ledger_changes()') is not null and to_regclass('public.my_balance') is not null$c$),
    ('006', $c$select to_regclass('public.cash_ledger') is not null and to_regclass('public.withdrawals') is not null and to_regclass('public.withdrawal_config') is not null and to_regclass('public.funding_pools') is not null$c$),
    ('007', $c$select to_regclass('public.audit_logs') is not null and to_regclass('public.supported_currencies') is not null and to_regclass('public.fx_quotes') is not null and to_regprocedure('public.log_config_change()') is not null$c$),
    ('008', $c$select to_regclass('public.reward_campaigns') is not null and to_regclass('public.referral_config') is not null and to_regclass('public.competitions') is not null and to_regprocedure('public.claim_reward(uuid)') is not null and to_regprocedure('public.display_name(text)') is not null$c$),
    ('009', $c$select to_regclass('public.reward_settings') is not null and to_regclass('public.fraud_flags') is not null and to_regclass('public.task_submissions') is not null and to_regprocedure('public.is_staff(text[])') is not null and to_regprocedure('public.daily_checkin()') is not null$c$),
    ('010', $c$select to_regclass('public.payments') is not null and to_regclass('public.payment_config') is not null and to_regclass('public.membership_plan_prices') is not null and to_regprocedure('public.settle_payment(text,bigint,text,jsonb)') is not null$c$),
    ('011', $c$select to_regclass('public.kyc_submissions') is not null and to_regclass('public.notifications') is not null and to_regclass('public.pool_funding_log') is not null and to_regprocedure('public.admin_withdrawal_action(uuid,text,text)') is not null and to_regprocedure('public.settle_withdrawal(text,text,numeric,numeric)') is not null and to_regprocedure('public._notify(uuid,text,text,text)') is not null$c$),
    ('012', $c$select coalesce((select price_usd from public.membership_plans where id = 2), 0) = 10 and coalesce((select enabled from public.payment_config where id = 1), true) = false$c$),
    ('013', $c$select to_regprocedure('public.my_mining()') is not null and to_regclass('public.mining_multipliers') is not null and to_regprocedure('public.maintain_all_mining()') is not null$c$),
    ('014', $c$select to_regclass('public.support_tickets') is not null and to_regclass('public.notification_preferences') is not null and to_regprocedure('public.mfa_ok()') is not null and to_regprocedure('public.create_support_ticket(text,text,text,text)') is not null$c$),
    ('015', $c$select to_regclass('public.crypto_networks') is not null and to_regclass('public.project_wallets') is not null and to_regprocedure('public.get_payment_options()') is not null$c$),
    ('016', $c$select to_regclass('public.purchase_orders') is not null and to_regclass('public.exchange_rates') is not null and to_regprocedure('public.create_purchase_order(smallint,smallint)') is not null$c$),
    ('017', $c$select to_regclass('public.reward_cycles') is not null and to_regclass('public.hsc_config') is not null and to_regprocedure('public.wallet_summary()') is not null$c$),
    ('018', $c$select to_regclass('public.p2p_traders') is not null and to_regprocedure('public.p2p_apply(jsonb)') is not null$c$),
    ('019', $c$select to_regclass('public.payment_checks') is not null and to_regprocedure('public.apply_payment_check(uuid,jsonb)') is not null$c$)
  ) v(version, check_sql) loop
    begin execute r.check_sql into ok; exception when others then ok := false; end;
    if coalesce(ok, false) then
      insert into public.schema_migrations(version, filename, note)
      select c.version, c.filename, 'detected from objects already in the database' from public.hc_migration_catalog() c where c.version = r.version
      on conflict (version) do nothing;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- Shows what is applied and what to run next.
create or replace function public.hc_migration_status() returns table(version text, filename text, status text, applied_at timestamptz, next_step text)
language sql stable as $$
  with s as (select c.version, c.filename, m.version as mv, m.applied_at from public.hc_migration_catalog() c left join public.schema_migrations m on m.version = c.version),
  nxt as (select min(version) as v from s where mv is null)
  select s.version, s.filename, case when s.mv is null then 'NOT APPLIED' else 'applied' end, s.applied_at,
         case when s.version = (select v from nxt) then '<-- RUN THIS NEXT' else '' end
  from s order by s.version $$;

revoke all on function public.hc_migration_catalog(), public.hc_require_migration(text), public.hc_record_migration(text,text), public.hc_detect_applied(), public.hc_migration_status() from public, anon, authenticated;

select public.hc_detect_applied() as migrations_recognised;
select * from public.hc_migration_status();
