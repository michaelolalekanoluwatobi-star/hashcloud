-- 019_verification_and_account.sql | Run AFTER 018. Safe to re-run. Only notifications you choose to delete are ever removed.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('019');

alter table public.purchase_orders add column if not exists checks integer not null default 0, add column if not exists last_checked_at timestamptz,
  add column if not exists last_result text, add column if not exists confirmations_seen integer, add column if not exists received numeric(30,10);
create table if not exists public.payment_checks (id bigint generated always as identity primary key, order_id uuid not null references public.purchase_orders(id), result text not null, detail jsonb, created_at timestamptz not null default now());
alter table public.payment_checks enable row level security;
drop policy if exists staff_read on public.payment_checks; create policy staff_read on public.payment_checks for select to authenticated using (public.is_staff(array['finance','admin','super_admin']));
revoke all on public.payment_checks from anon, authenticated; grant select on public.payment_checks to authenticated;

-- Orders waiting to be checked (all of them, or one member's)
create or replace function public.orders_to_check(p_user uuid) returns table(id uuid, txid text, address text, asset text, family text, contract text, decimals smallint)
language sql security definer set search_path = public as $$
  select o.id,o.txid,o.receiving_address,n.asset,n.family,n.token_contract,n.decimals from public.purchase_orders o join public.crypto_networks n on n.id=o.network_id
  where o.status in ('pending_verification','confirming') and o.txid is not null and (p_user is null or o.user_id=p_user)
    and (o.last_checked_at is null or o.last_checked_at < now() - interval '45 seconds') order by o.last_checked_at nulls first limit 20 $$;

-- THE decision. Only the server function calls this, with facts it read from the blockchain.
create or replace function public.apply_payment_check(p_order uuid, p jsonb) returns text language plpgsql security definer set search_path = public as $$
declare o public.purchase_orders; n public.crypto_networks; pl public.membership_plans; st text; why text; amt numeric; conf int; t timestamptz; sid uuid;
begin
  select * into o from public.purchase_orders where id=p_order for update;
  if not found or o.status not in ('pending_verification','confirming') then return 'skipped'; end if;
  select * into n from public.crypto_networks where id=o.network_id;
  amt := coalesce((p->>'received')::numeric,0); conf := coalesce((p->>'confirmations')::int,0);
  t := case when p->>'tx_time' is not null then to_timestamp((p->>'tx_time')::bigint) end;
  if p->>'error' is not null then st := o.status; why := 'Could not reach the blockchain service; will retry';
  elsif not coalesce((p->>'found')::boolean,false) then st := case when o.submitted_at < now()-interval '24 hours' then 'under_review' else o.status end; why := 'Transaction not found yet';
  elsif not coalesce((p->>'success')::boolean,false) then st := 'failed'; why := 'The transaction failed on the blockchain';
  elsif t is not null and t < o.created_at - interval '10 minutes' then st := 'failed'; why := 'This transaction is older than your order';
  elsif amt <= 0 then st := 'failed'; why := 'It did not send this asset to the Hashcloud address';
  elsif amt < o.amount_due then st := 'underpaid'; why := 'Amount received is less than the amount due';
  elsif amt > o.amount_due*1.005 then st := 'overpaid'; why := 'More than the amount due was received; support will review';
  elsif t is not null and t > o.expires_at then st := 'under_review'; why := 'Sent after the payment window';
  elsif o.sender_address is not null and p->>'sender' is not null and lower(o.sender_address) <> lower(p->>'sender') then st := 'under_review'; why := 'Sender address does not match';
  elsif (n.confirmation_rule='finalized' and not coalesce((p->>'finalized')::boolean,false)) or (n.confirmation_rule<>'finalized' and conf < greatest(n.confirmations,1)) then
    st := 'confirming'; why := 'Waiting for confirmations ('||conf||' of '||n.confirmations||')';
  else
    select * into pl from public.membership_plans where id=o.plan_id;
    select id into sid from public.mining_sessions where user_id=o.user_id and status='active';
    if sid is not null then perform public._close_session(sid, now()); perform public._credit_session(sid, true); end if;
    update public.memberships set status='expired' where user_id=o.user_id and status='active';
    insert into public.memberships(user_id,plan_id,expires_at) values (o.user_id,o.plan_id, now()+make_interval(days => coalesce(pl.duration_days,30)));
    st := 'credited'; why := 'Payment confirmed';
    insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (null,'MEMBERSHIP_ACTIVATED','purchase_orders',o.id::text,p);
    perform public._notify(o.user_id,'membership','Payment confirmed','Your '||pl.name||' membership is now active.');
  end if;
  update public.purchase_orders set status=st, last_result=why, checks=checks+1, last_checked_at=now(), confirmations_seen=conf, received=case when p->>'received' is not null then amt end where id=o.id;
  insert into public.payment_checks(order_id,result,detail) values (o.id,st||': '||why,p);
  if st <> o.status and st in ('failed','underpaid','overpaid','under_review') then perform public._notify(o.user_id,'payment','Payment '||replace(st,'_',' '),why||'. Reference '||o.reference); end if;
  return st;
end $$;
revoke all on function public.orders_to_check(uuid), public.apply_payment_check(uuid,jsonb) from public, anon, authenticated;
grant execute on function public.orders_to_check(uuid), public.apply_payment_check(uuid,jsonb) to service_role;

-- Keep the profile email in step, and raise a security alert on password or email changes
create or replace function public.on_auth_change() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.email is distinct from old.email then update public.profiles set email=new.email where id=new.id;
    perform public._notify(new.id,'security','Email address changed','Your account email is now '||new.email||'.'); end if;
  if new.encrypted_password is distinct from old.encrypted_password then perform public._notify(new.id,'security','Password changed','If this was not you, contact support now.'); end if;
  return new;
exception when others then return new;   -- never block sign-in housekeeping
end $$;
drop trigger if exists hc_auth_change on auth.users;
create trigger hc_auth_change after update of email, encrypted_password on auth.users for each row execute function public.on_auth_change();

-- Notification clearing: removes inbox entries only. No reward, payment or history record is touched.
create or replace function public.delete_notifications(p_ids bigint[]) returns void language sql security definer set search_path = public as $$
  delete from public.notifications where user_id=auth.uid() and (p_ids is null or id = any(p_ids)) $$;

-- Verified traders are listed even before they publish a matching offer
create or replace function public.p2p_directory(p_country text) returns table(trading_name text, online boolean, offers bigint)
language sql stable security definer set search_path = public as $$
  select t.trading_name, t.online, (select count(*) from public.p2p_offers o where o.trader_id=t.user_id and o.active and o.country=p_country)
  from public.p2p_traders t where auth.uid() is not null and t.status='active' and p_country = any(t.countries) order by t.online desc, t.trading_name limit 50 $$;

-- Web push
alter table public.notifications add column if not exists pushed_at timestamptz;
update public.notifications set pushed_at=now() where pushed_at is null and created_at < now() - interval '10 minutes';
create table if not exists public.push_subscriptions (endpoint text primary key, user_id uuid not null references public.profiles(id) on delete cascade, p256dh text not null, auth_key text not null, created_at timestamptz not null default now());
alter table public.push_subscriptions enable row level security; revoke all on public.push_subscriptions from anon, authenticated;
create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text) returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_endpoint !~ '^https://' then raise exception 'bad_subscription'; end if;
  insert into public.push_subscriptions(endpoint,user_id,p256dh,auth_key) values (p_endpoint,auth.uid(),p_p256dh,p_auth)
  on conflict (endpoint) do update set user_id=excluded.user_id, p256dh=excluded.p256dh, auth_key=excluded.auth_key;
end $$;
create or replace function public.remove_push_subscription(p_endpoint text) returns void language sql security definer set search_path = public as $$
  delete from public.push_subscriptions where endpoint=p_endpoint and user_id=auth.uid() $$;
grant select, update, delete on public.push_subscriptions to service_role;
revoke all on function public.delete_notifications(bigint[]), public.p2p_directory(text), public.save_push_subscription(text,text,text), public.remove_push_subscription(text), public.on_auth_change() from public, anon;
grant execute on function public.delete_notifications(bigint[]), public.p2p_directory(text), public.save_push_subscription(text,text,text), public.remove_push_subscription(text) to authenticated;

-- Record that this migration finished.
select public.hc_record_migration('019','019_verification_and_account.sql');
