-- 010_payments_memberships.sql | Run AFTER 009. Safe to re-run. Does not delete data.
-- Paystack membership payments. A membership is activated ONLY by trusted server code after Paystack confirms the payment.
-- Membership payments are revenue records. They never enter the cash ledger and never fund withdrawals.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('010');

alter table public.membership_plans add column if not exists duration_days integer check (duration_days is null or duration_days > 0);  -- NULL = permanent (decision pending)

create table if not exists public.payment_config (id smallint primary key check (id=1), enabled boolean not null default false, charge_currency text not null default 'NGN' references public.supported_currencies(code));
insert into public.payment_config(id) values (1) on conflict (id) do nothing;
-- Prices you charge in each currency. YOU set these; nothing is converted from a hardcoded exchange rate.
create table if not exists public.membership_plan_prices (
  plan_id smallint not null references public.membership_plans(id), currency text not null references public.supported_currencies(code),
  amount_minor bigint not null check (amount_minor > 0), is_active boolean not null default true, primary key (plan_id, currency));
create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(), user_id uuid not null references public.profiles(id) on delete restrict,
  plan_id smallint not null references public.membership_plans(id), provider text not null default 'paystack',
  reference text not null unique, currency text not null, amount_minor bigint not null check (amount_minor > 0),
  status text not null default 'initiated' check (status in ('initiated','success','failed','amount_mismatch')),
  provider_payload jsonb, membership_id uuid references public.memberships(id), created_at timestamptz not null default now(), paid_at timestamptz);
create index if not exists payments_user_idx on public.payments(user_id, created_at desc);
create table if not exists public.webhook_events (id bigint generated always as identity primary key, provider text not null, event text not null, reference text not null, payload jsonb, received_at timestamptz not null default now(), unique (provider, event, reference));

alter table public.payment_config enable row level security; alter table public.membership_plan_prices enable row level security;
alter table public.payments enable row level security; alter table public.webhook_events enable row level security;
drop policy if exists pc_read on public.payment_config; create policy pc_read on public.payment_config for select to authenticated using (true);
drop policy if exists pp_read on public.membership_plan_prices; create policy pp_read on public.membership_plan_prices for select to authenticated using (is_active);
drop policy if exists pay_own on public.payments; create policy pay_own on public.payments for select to authenticated using (user_id = auth.uid());
revoke all on public.payment_config, public.membership_plan_prices, public.payments, public.webhook_events from anon, authenticated;
grant select on public.payment_config, public.membership_plan_prices, public.payments to authenticated;

-- Called only by the Edge Functions (service role) after Paystack confirms a charge. Idempotent: safe to call twice.
create or replace function public.settle_payment(p_reference text, p_amount_minor bigint, p_currency text, p_payload jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare p public.payments; dur integer; mid uuid;
begin
  select * into p from public.payments where reference = p_reference for update;
  if not found then return 'unknown_reference'; end if;
  if p.status = 'success' then return 'already_settled'; end if;
  if p_currency <> p.currency or p_amount_minor <> p.amount_minor then
    update public.payments set status='amount_mismatch', provider_payload=p_payload where id=p.id;
    insert into public.fraud_flags(user_id,kind,severity,details) values (p.user_id,'payment_mismatch','high',jsonb_build_object('reference',p_reference,'expected',p.amount_minor,'received',p_amount_minor));
    return 'amount_mismatch';
  end if;
  select duration_days into dur from public.membership_plans where id = p.plan_id;
  update public.memberships set status='expired' where user_id = p.user_id and status = 'active';
  insert into public.memberships(user_id,plan_id,expires_at) values (p.user_id, p.plan_id, case when dur is null then null else now() + make_interval(days => dur) end) returning id into mid;
  update public.payments set status='success', paid_at=now(), membership_id=mid, provider_payload=p_payload where id=p.id;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (null,'MEMBERSHIP_ACTIVATED','payments',p.id::text,jsonb_build_object('reference',p_reference,'plan_id',p.plan_id,'user_id',p.user_id));
  return 'activated';
end $$;
create or replace function public.mark_payment_failed(p_reference text, p_payload jsonb) returns void language sql security definer set search_path = public as $$
  update public.payments set status='failed', provider_payload=p_payload where reference=p_reference and status='initiated' $$;
revoke all on function public.settle_payment(text,bigint,text,jsonb), public.mark_payment_failed(text,jsonb) from public, anon, authenticated;
grant execute on function public.settle_payment(text,bigint,text,jsonb), public.mark_payment_failed(text,jsonb) to service_role;

do $$ declare t text; begin
  foreach t in array array['payment_config','membership_plan_prices'] loop
    execute format('drop trigger if exists audit_%1$s on public.%1$I', t);
    execute format('create trigger audit_%1$s after insert or update or delete on public.%1$I for each row execute function public.log_config_change()', t);
  end loop; end $$;

-- Record that this migration finished.
select public.hc_record_migration('010','010_payments_memberships.sql');
