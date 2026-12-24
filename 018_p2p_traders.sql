-- 018_p2p_traders.sql | Run AFTER 017. Safe to re-run. Deletes nothing.
-- P2P trader applications, Super Admin approval, trader role, offers and listings.
-- NO MONEY MOVES: trading is locked off by a database rule until escrow, orders and disputes are built.
create table if not exists public.p2p_config (id smallint primary key check (id=1), trading_enabled boolean not null default false,
  constraint p2p_trading_locked check (trading_enabled = false));
insert into public.p2p_config(id) values (1) on conflict (id) do nothing;
create table if not exists public.p2p_countries (code text primary key, name text not null, currency text not null, enabled boolean not null default true);
insert into public.p2p_countries(code,name,currency) values ('NG','Nigeria','NGN'),('US','United States','USD'),('GB','United Kingdom','GBP'),('EU','Eurozone','EUR'),
 ('GH','Ghana','GHS'),('KE','Kenya','KES'),('ZA','South Africa','ZAR'),('CA','Canada','CAD') on conflict (code) do nothing;
create table if not exists public.p2p_applications (
  id uuid primary key default gen_random_uuid(), user_id uuid not null unique references public.profiles(id) on delete cascade,
  full_name text not null, country text not null references public.p2p_countries(code), region text not null, email text not null, phone text not null,
  trading_name text not null, countries text[] not null, cryptos text[] not null, methods text not null, capacity text not null, experience text, notes text,
  status text not null default 'submitted' check (status in ('submitted','under_review','approved','rejected','info_required')),
  admin_message text, reviewed_by uuid references public.profiles(id), reviewed_at timestamptz, created_at timestamptz not null default now(), updated_at timestamptz not null default now());
create table if not exists public.p2p_traders (
  user_id uuid primary key references public.profiles(id) on delete cascade, trading_name text not null,
  status text not null default 'active' check (status in ('active','suspended','revoked')), online boolean not null default false,
  countries text[] not null, approved_by uuid references public.profiles(id), approved_at timestamptz not null default now());
-- names that differ only by capitals, spaces or symbols count as the same name
create unique index if not exists p2p_trader_name_uq on public.p2p_traders ((regexp_replace(lower(trading_name),'[^a-z0-9]','','g')));
create table if not exists public.p2p_offers (
  id uuid primary key default gen_random_uuid(), trader_id uuid not null references public.p2p_traders(user_id) on delete cascade,
  side text not null check (side in ('buy','sell')), crypto text not null check (crypto in ('BTC','ETH','SOL','USDT')), country text not null references public.p2p_countries(code),
  rate numeric(24,6) not null check (rate > 0), min_amount numeric(18,2) not null check (min_amount > 0), max_amount numeric(18,2) not null, method text not null,
  active boolean not null default true, created_at timestamptz not null default now(), check (max_amount >= min_amount));
alter table public.p2p_config enable row level security; alter table public.p2p_countries enable row level security; alter table public.p2p_applications enable row level security;
alter table public.p2p_traders enable row level security; alter table public.p2p_offers enable row level security;
drop policy if exists p2c on public.p2p_countries; create policy p2c on public.p2p_countries for select to authenticated using (true);
drop policy if exists p2a on public.p2p_applications; create policy p2a on public.p2p_applications for select to authenticated using (user_id = auth.uid() or public.is_staff(array['super_admin']));
drop policy if exists p2t on public.p2p_traders; create policy p2t on public.p2p_traders for select to authenticated using (user_id = auth.uid() or public.is_staff(array['super_admin']));
drop policy if exists p2o on public.p2p_offers; create policy p2o on public.p2p_offers for select to authenticated using (trader_id = auth.uid() or public.is_staff(array['super_admin']));
revoke all on public.p2p_config, public.p2p_countries, public.p2p_applications, public.p2p_traders, public.p2p_offers from anon, authenticated;
grant select on public.p2p_countries, public.p2p_applications, public.p2p_traders, public.p2p_offers to authenticated;

create or replace function public.p2p_name_ok(p text) returns boolean language sql immutable as $$
  select p ~ '^[A-Za-z0-9][A-Za-z0-9 ]{2,29}$' and regexp_replace(lower(p),'[^a-z0-9]','','g') !~ '(hashcloud|admin|support|official|verified|staff|moderator)' $$;

create or replace function public.p2p_apply(a jsonb) returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); st text; cs text[]; cr text[];
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if not public.mfa_ok() then raise exception 'mfa_required'; end if;
  if not exists (select 1 from public.profiles where id=uid and status='active') then raise exception 'account_suspended'; end if;
  select array_agg(x) into cs from jsonb_array_elements_text(a->'countries') x where x in (select code from public.p2p_countries where enabled);
  select array_agg(x) into cr from jsonb_array_elements_text(a->'cryptos') x where x in ('BTC','ETH','SOL','USDT');
  if cs is null or cr is null or length(coalesce(a->>'full_name',''))<3 or length(coalesce(a->>'phone',''))<7 or length(coalesce(a->>'region',''))<2
     or length(coalesce(a->>'methods',''))<3 or length(coalesce(a->>'capacity',''))<1 then raise exception 'incomplete'; end if;
  if not public.p2p_name_ok(a->>'trading_name') then raise exception 'bad_name'; end if;
  if exists (select 1 from public.p2p_traders where regexp_replace(lower(trading_name),'[^a-z0-9]','','g') = regexp_replace(lower(a->>'trading_name'),'[^a-z0-9]','','g') and user_id<>uid) then raise exception 'name_taken'; end if;
  select status into st from public.p2p_applications where user_id=uid for update;
  if st is not null and st not in ('rejected','info_required') then raise exception 'already_applied'; end if;
  insert into public.p2p_applications(user_id,full_name,country,region,email,phone,trading_name,countries,cryptos,methods,capacity,experience,notes)
  values (uid,left(a->>'full_name',100),a->>'country',left(a->>'region',80),(select email from public.profiles where id=uid),left(a->>'phone',30),a->>'trading_name',cs,cr,
          left(a->>'methods',300),left(a->>'capacity',100),left(a->>'experience',600),left(a->>'notes',600))
  on conflict (user_id) do update set full_name=excluded.full_name,country=excluded.country,region=excluded.region,phone=excluded.phone,trading_name=excluded.trading_name,
    countries=excluded.countries,cryptos=excluded.cryptos,methods=excluded.methods,capacity=excluded.capacity,experience=excluded.experience,notes=excluded.notes,status='submitted',admin_message=null,updated_at=now();
end $$;

create or replace function public.admin_p2p_decide(p_id uuid, p_action text, p_message text) returns void language plpgsql security definer set search_path = public as $$
declare a public.p2p_applications;
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  select * into a from public.p2p_applications where id=p_id for update; if not found then raise exception 'not_found'; end if;
  if a.status not in ('submitted','under_review','info_required') then raise exception 'already_decided'; end if;
  if p_action='approve' then
    if (select kyc_status from public.profiles where id=a.user_id) <> 'verified' then raise exception 'identity_not_verified'; end if;
    begin insert into public.p2p_traders(user_id,trading_name,countries,approved_by) values (a.user_id,a.trading_name,a.countries,auth.uid())
      on conflict (user_id) do update set trading_name=excluded.trading_name,countries=excluded.countries,status='active',approved_by=excluded.approved_by,approved_at=now();
    exception when unique_violation then raise exception 'name_taken'; end;
  elsif p_action in ('reject','info') and coalesce(trim(p_message),'')='' then raise exception 'reason_required';
  elsif p_action not in ('review','reject','info') then raise exception 'bad_action'; end if;
  update public.p2p_applications set status=case p_action when 'approve' then 'approved' when 'reject' then 'rejected' when 'info' then 'info_required' else 'under_review' end,
    admin_message=nullif(trim(coalesce(p_message,'')),''), reviewed_by=auth.uid(), reviewed_at=now(), updated_at=now() where id=p_id;
  perform public._notify(a.user_id,'security','P2P trader application updated','Open P2P Trade to see the status of your application.');
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'P2P_'||upper(p_action),'p2p_applications',p_id::text,jsonb_build_object('message',p_message,'user_id',a.user_id));
end $$;
create or replace function public.admin_p2p_trader(p_user uuid, p_status text, p_name text, p_reason text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'reason_required'; end if;
  if nullif(trim(coalesce(p_name,'')),'') is not null and not public.p2p_name_ok(trim(p_name)) then raise exception 'bad_name'; end if;
  update public.p2p_traders set status=p_status, trading_name=coalesce(nullif(trim(p_name),''),trading_name), online=case when p_status='active' then online else false end where user_id=p_user;
  if not found then raise exception 'not_found'; end if;
  perform public._notify(p_user,'security','P2P trader status: '||p_status,p_reason);
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'P2P_TRADER_'||upper(p_status),'p2p_traders',p_user::text,jsonb_build_object('reason',p_reason,'name',p_name));
end $$;
create or replace function public.p2p_set_online(p boolean) returns void language plpgsql security definer set search_path = public as $$
begin update public.p2p_traders set online=p where user_id=auth.uid() and status='active'; if not found then raise exception 'not_a_trader'; end if; end $$;
create or replace function public.p2p_add_offer(o jsonb) returns void language plpgsql security definer set search_path = public as $$
declare t public.p2p_traders;
begin
  select * into t from public.p2p_traders where user_id=auth.uid() and status='active' for update; if not found then raise exception 'not_a_trader'; end if;
  if not ((o->>'country') = any(t.countries)) then raise exception 'country_not_approved'; end if;
  if (select count(*) from public.p2p_offers where trader_id=t.user_id and active) >= 20 then raise exception 'too_many'; end if;
  insert into public.p2p_offers(trader_id,side,crypto,country,rate,min_amount,max_amount,method)
  values (t.user_id,o->>'side',o->>'crypto',o->>'country',(o->>'rate')::numeric,(o->>'min')::numeric,(o->>'max')::numeric,left(o->>'method',60));
end $$;
create or replace function public.p2p_remove_offer(p uuid) returns void language sql security definer set search_path = public as $$
  update public.p2p_offers set active=false where id=p and trader_id=auth.uid() $$;
-- "side" is the customer's side: a customer who BUYS sees traders' sell offers. No personal data is returned.
create or replace function public.p2p_listings(p_side text, p_country text, p_crypto text) returns table(trading_name text, rate numeric, currency text, min_amount numeric, max_amount numeric, method text)
language sql stable security definer set search_path = public as $$
  select t.trading_name, o.rate, c.currency, o.min_amount, o.max_amount, o.method
  from public.p2p_offers o join public.p2p_traders t on t.user_id=o.trader_id join public.p2p_countries c on c.code=o.country join public.profiles p on p.id=t.user_id
  where auth.uid() is not null and t.status='active' and t.online and p.status='active' and o.active and c.enabled
    and o.side = case p_side when 'buy' then 'sell' else 'buy' end and o.country=p_country and o.crypto=p_crypto order by o.rate limit 50 $$;
create or replace function public.admin_p2p_country(p_code text, p_enabled boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff(array['super_admin']) then raise exception 'not_authorized'; end if;
  update public.p2p_countries set enabled=p_enabled where code=p_code;
  insert into public.audit_logs(actor_id,action,table_name,row_pk,new_data) values (auth.uid(),'P2P_COUNTRY','p2p_countries',p_code,jsonb_build_object('enabled',p_enabled));
end $$;
revoke all on function public.p2p_apply(jsonb), public.admin_p2p_decide(uuid,text,text), public.admin_p2p_trader(uuid,text,text,text), public.p2p_set_online(boolean),
  public.p2p_add_offer(jsonb), public.p2p_remove_offer(uuid), public.p2p_listings(text,text,text), public.admin_p2p_country(text,boolean) from public, anon;
grant execute on function public.p2p_apply(jsonb), public.admin_p2p_decide(uuid,text,text), public.admin_p2p_trader(uuid,text,text,text), public.p2p_set_online(boolean),
  public.p2p_add_offer(jsonb), public.p2p_remove_offer(uuid), public.p2p_listings(text,text,text), public.admin_p2p_country(text,boolean) to authenticated;
