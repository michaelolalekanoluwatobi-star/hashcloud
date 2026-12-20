-- 001_initial_schema.sql
-- Purpose: shared types and helpers. Safe to run more than once. Changes no existing data.
-- Safety check: stops with a clear message if an earlier migration has not been applied.
select public.hc_require_migration('001');

do $$ begin
  create type public.app_role as enum ('member','support','finance','admin','super_admin');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.account_status as enum ('active','suspended');
exception when duplicate_object then null; end $$;

create or replace function public.set_updated_at() returns trigger
language plpgsql as $$ begin new.updated_at = now(); return new; end $$;

-- Record that this migration finished.
select public.hc_record_migration('001','001_initial_schema.sql');
