-- 012_usd_pricing_disable_naira.sql | Run AFTER 011. Safe to re-run. Deletes NOTHING.
-- Phase 4: USD membership pricing from ONE place (membership_plans), 30-day paid memberships,
-- $20 minimum withdrawal, and retirement of the old Naira / Paystack configuration.

-- 1. Official USD prices (the single source of truth; every page and the app read these rows)
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('012');

update public.membership_plans p set price_usd = v.price from (values (1,0),(2,10),(3,25),(4,50),(5,100),(6,200)) as v(id,price)
 where p.id = v.id and p.price_usd is distinct from v.price;

-- 2. Paid memberships last 30 days from activation; Free never expires (NULL = no expiry)
update public.membership_plans set duration_days = 30 where id in (2,3,4,5,6) and duration_days is distinct from 30;
update public.membership_plans set duration_days = null where id = 1;

-- 3. Retire the Naira / Paystack configuration. Rows are kept as history, only switched off.
update public.payment_config set enabled = false where id = 1;
update public.supported_currencies set enabled = false where code = 'NGN';
update public.membership_plan_prices set is_active = false where currency = 'NGN';
comment on table public.membership_plan_prices is 'RETIRED: historical Naira prices, kept for records. USD prices live in membership_plans.price_usd.';
comment on table public.payments is 'HISTORICAL: earlier Paystack payments. New purchases use crypto purchase orders.';
comment on table public.fx_quotes is 'HISTORICAL: earlier USD-to-NGN payout quotes.';

-- 4. Standard minimum withdrawal is $20 (only replaces the old untouched $25 default)
update public.withdrawal_config set min_amount_usd = 20 where id = 1 and min_amount_usd = 25;

-- 5. The old bank-based withdrawal request function is retired: bank withdrawals are not part of Hashcloud.
revoke all on function public.request_withdrawal(numeric,text,text,text,uuid) from public, anon, authenticated;

-- Record that this migration finished.
select public.hc_record_migration('012','012_usd_pricing_disable_naira.sql');
