-- 016_purchase_orders.sql | Run AFTER 015. Safe to re-run. Deletes nothing.
-- Phase 9: pending crypto purchase orders with a locked 30-minute quote. NOTHING here activates a membership:
-- activation only happens after blockchain verification (Phase 10). Keep purchases switched OFF until then.

-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('016');

create table if not exists public.exchange_rates (
  id bigint generated always as identity primary key, asset text not null check (asset in ('BTC','ETH','SOL','USDT')),
  usd_price numeric(24,8) not null check (usd_price > 0), provider text not null, fetched_at timestamptz not null default now());
create index if not exists exchange_rates_latest_idx on public.exchange_rates(asset, fetched_at desc);

create table if not exists public.purchase_orders (
  id uuid primary key default gen_random_uuid(), reference text not null unique,
  user_id uuid not null references public.profiles(id) on delete restrict,
  plan_id smallint not null references public.membership_plans(id),
  network_id smallint not null references public.crypto_networks(id),
  wallet_id uuid not null references public.project_wallets(id),
  receiving_address text not null, memo text,                  -- snapshot: stays correct even if the address is later rotated
  price_usd numeric(10,2) not null check (price_usd > 0), usd_rate numeric(24,8) not null, rate_provider text not null,
  amount_due numeric(30,10) not null check (amount_due > 0),
  status text not null default 'pending_payment' check (status in ('pending_payment','pending_verification','confirming','under_review','verified','credited','underpaid','overpaid','failed','rejected','expired','cancelled')),
  txid text, sender_address text, submitted_at timestamptz,
  created_at timestamptz not null default now(), expires_at timestamptz not null, updated_at timestamptz not null default now());
create index if not exists purchase_orders_user_idx on public.purchase_orders(user_id, created_at desc);
-- a transaction hash can belong to one order only, and two open orders never ask for the same amount on the same network
create unique index if not exists purchase_orders_txid_uq on public.purchase_orders(network_id, lower(txid)) where txid is not null;
create unique index if not exists purchase_orders_amount_uq on public.purchase_orders(network_id, amount_due) where status in ('pending_payment','pending_verification','confirming','under_review','underpaid');

alter table public.exchange_rates enable row level security; alter table public.purchase_orders enable row level security;
drop policy if exists po_own on public.purchase_orders; create policy po_own on public.purchase_orders for select to authenticated using (user_id = auth.uid());
drop policy if exists staff_read on public.purchase_orders; create policy staff_read on public.purchase_orders for select to authenticated using (public.is_staff(array['finance','admin','super_admin']));
drop policy if exists staff_read on public.exchange_rates; create policy staff_read on public.exchange_rates for select to authenticated using (public.is_staff(array['finance','admin','super_admin']));
revoke all on public.exchange_rates, public.purchase_orders from anon, authenticated;      -- rates are written only by the server function
grant select on public.exchange_rates, public.purchase_orders to authenticated;
drop trigger if exists purchase_orders_touch on public.purchase_orders;
create trigger purchase_orders_touch before update on public.purchase_orders for each row execute function public.set_updated_at();

create or replace function public.create_purchase_order(p_plan smallint, p_network smallint) returns public.purchase_orders
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); pl public.membership_plans; n public.crypto_networks; w public.project_wallets; r public.exchange_rates;
        cur_order smallint; base numeric; step numeric; amt numeric; o public.purchase_orders; ref text; i integer;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not public.mfa_ok() then raise exception 'mfa_required'; end if;
  perform 1 from public.profiles where id = uid and status = 'active' for update;      -- one request at a time per member
  if not found then raise exception 'account_suspended'; end if;
  if not exists (select 1 from public.crypto_settings where id = 1 and membership_purchases_enabled) then raise exception 'purchases_closed'; end if;
  select * into pl from public.membership_plans where id = p_plan and is_active and price_usd > 0;
  if not found then raise exception 'plan_unavailable'; end if;
  select p.sort_order into cur_order from public.memberships m join public.membership_plans p on p.id = m.plan_id
    where m.user_id = uid and m.status = 'active' and (m.expires_at is null or m.expires_at > now()) limit 1;
  if coalesce(cur_order,0) >= pl.sort_order then raise exception 'not_an_upgrade'; end if;
  select * into n from public.crypto_networks where id = p_network and payments_enabled;
  if not found then raise exception 'network_unavailable'; end if;
  select * into w from public.project_wallets where network_id = n.id and status = 'active';
  if not found then raise exception 'network_unavailable'; end if;
  update public.purchase_orders set status = 'expired' where user_id = uid and status = 'pending_payment' and expires_at <= now();
  if exists (select 1 from public.purchase_orders where user_id = uid and status in ('pending_payment','pending_verification','confirming','under_review','underpaid')) then raise exception 'order_already_open'; end if;
  select * into r from public.exchange_rates where asset = n.asset and fetched_at > now() - interval '5 minutes' order by fetched_at desc limit 1;
  if not found then raise exception 'rate_unavailable'; end if;
  -- the amount carries a tiny unique tag (a few cents at most) so a payment can be matched to exactly one order
  step := case n.asset when 'BTC' then 0.00000001 when 'ETH' then 0.00000001 when 'SOL' then 0.000001 else 0.0001 end;
  base := ceil((pl.price_usd / r.usd_price) / step) * step;
  for i in 1..200 loop
    amt := base + (1 + floor(random() * 99))::int * step;
    exit when not exists (select 1 from public.purchase_orders where network_id = n.id and amount_due = amt and (status in ('pending_payment','pending_verification','confirming','under_review','underpaid') or created_at > now() - interval '7 days'));
    amt := null;
  end loop;
  if amt is null then raise exception 'try_again'; end if;
  ref := 'HC-P-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
  insert into public.purchase_orders(reference,user_id,plan_id,network_id,wallet_id,receiving_address,memo,price_usd,usd_rate,rate_provider,amount_due,expires_at)
  values (ref,uid,pl.id,n.id,w.id,w.address,w.memo,pl.price_usd,r.usd_price,r.provider,amt,now() + interval '30 minutes') returning * into o;
  perform public._notify(uid,'payment','Membership purchase pending','Complete your payment for '||pl.name||'. Your membership activates after the transaction is verified. Reference '||ref||'.');
  return o;
end $$;

-- A submitted hash is only a REFERENCE for verification. It never proves payment and never activates anything.
create or replace function public.submit_purchase_tx(p_order uuid, p_txid text, p_sender text) returns public.purchase_orders
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); o public.purchase_orders; fam text; t text := trim(coalesce(p_txid,'')); s text := nullif(trim(coalesce(p_sender,'')),'');
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select * into o from public.purchase_orders where id = p_order and user_id = uid for update;
  if not found then raise exception 'not_found'; end if;
  if o.status not in ('pending_payment','expired') then raise exception 'cannot_submit_now'; end if;
  if o.created_at < now() - interval '7 days' then raise exception 'order_too_old'; end if;
  select family into fam from public.crypto_networks where id = o.network_id;
  if not (case fam when 'bitcoin' then t ~ '^[0-9a-fA-F]{64}$' when 'evm' then t ~ '^0x[0-9a-fA-F]{64}$' else t ~ '^[1-9A-HJ-NP-Za-km-z]{64,90}$' end) then raise exception 'invalid_txid'; end if;
  if s is not null and not public.hc_valid_address(fam, s) then raise exception 'invalid_sender'; end if;
  begin
    update public.purchase_orders set txid = t, sender_address = s, submitted_at = now(),
      status = case when expires_at > now() then 'pending_verification' else 'under_review' end      -- late payments go to a person
      where id = o.id returning * into o;
  exception when unique_violation then raise exception 'transaction_already_used'; end;
  perform public._notify(uid,'payment','Payment awaiting verification','Your transaction for '||o.reference||' was submitted. Your membership activates only after blockchain verification.');
  return o;
end $$;
create or replace function public.cancel_purchase_order(p_order uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  update public.purchase_orders set status = 'cancelled' where id = p_order and user_id = auth.uid() and status = 'pending_payment' and txid is null;
  if not found then raise exception 'cannot_cancel'; end if;
end $$;
revoke all on function public.create_purchase_order(smallint,smallint), public.submit_purchase_tx(uuid,text,text), public.cancel_purchase_order(uuid) from public, anon;
grant execute on function public.create_purchase_order(smallint,smallint), public.submit_purchase_tx(uuid,text,text), public.cancel_purchase_order(uuid) to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('016','016_purchase_orders.sql');
