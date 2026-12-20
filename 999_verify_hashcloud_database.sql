-- 999_verify_hashcloud_database.sql | Read-only check. Safe to run any time, as many times as you like. It changes nothing.
-- Paste it into Supabase SQL Editor and press Run. The FIRST row is a summary. Problem rows come next; passing rows are last.
-- Status meanings: OK = present and correct | MISSING = not found | FAIL = present but wrong or unsafe | CONFLICT = an object from the
-- abandoned duplicate 011 draft is present | CHECK = a value differs from the approved setting | INFO = a launch switch you should know about.

create or replace function pg_temp.hc_q(p_sql text) returns text language plpgsql as $$
declare r text; begin execute p_sql into r; return r; exception when others then return null; end $$;

with checks(section, object, status, detail) as (
  select 'table', t, case when to_regclass('public.'||t) is not null then 'OK' else 'MISSING' end, null::text
    from unnest(array['profiles','membership_plans','memberships','mining_config','mining_sessions','hashcoin_ledger','funding_pools','withdrawal_config','withdrawals','cash_ledger','audit_logs','supported_currencies','fx_quotes','reward_campaigns','reward_claims','referral_config','referral_rewards','competitions','competition_entries','reward_settings','checkin_state','task_submissions','fraud_salt','device_signals','risk_scores','fraud_flags','competition_prizes','prize_awards','payment_config','membership_plan_prices','payments','webhook_events','notifications','kyc_submissions','pool_funding_log','mining_multipliers','my_balance','cash_balances']) t
  union all
  select 'column', v.t||'.'||v.c, case when to_regclass('public.'||v.t) is null then 'MISSING'
      when exists (select 1 from information_schema.columns ic where ic.table_schema='public' and ic.table_name=v.t and ic.column_name=v.c) then 'OK' else 'MISSING' end, null
    from (values
    ('profiles','id'),
    ('profiles','email'),
    ('profiles','full_name'),
    ('profiles','referral_code'),
    ('profiles','referred_by'),
    ('profiles','role'),
    ('profiles','status'),
    ('profiles','created_at'),
    ('profiles','updated_at'),
    ('profiles','kyc_status'),
    ('profiles','phone'),
    ('profiles','phone_verified'),
    ('profiles','referral_source'),
    ('profiles','mining_mode'),
    ('membership_plans','id'),
    ('membership_plans','name'),
    ('membership_plans','price_usd'),
    ('membership_plans','hash_power'),
    ('membership_plans','sort_order'),
    ('membership_plans','is_active'),
    ('membership_plans','created_at'),
    ('membership_plans','duration_days'),
    ('memberships','id'),
    ('memberships','user_id'),
    ('memberships','plan_id'),
    ('memberships','status'),
    ('memberships','started_at'),
    ('memberships','expires_at'),
    ('memberships','created_at'),
    ('mining_config','id'),
    ('mining_config','enabled'),
    ('mining_config','reward_per_hp_hour'),
    ('mining_config','max_session_hours'),
    ('mining_config','updated_at'),
    ('mining_sessions','id'),
    ('mining_sessions','user_id'),
    ('mining_sessions','hash_power'),
    ('mining_sessions','reward_rate'),
    ('mining_sessions','max_seconds'),
    ('mining_sessions','started_at'),
    ('mining_sessions','ended_at'),
    ('mining_sessions','status'),
    ('mining_sessions','reward'),
    ('mining_sessions','created_at'),
    ('mining_sessions','valid_until'),
    ('mining_sessions','claimed'),
    ('mining_sessions','claimed_bonus'),
    ('mining_sessions','mode'),
    ('mining_sessions','last_credit_at'),
    ('hashcoin_ledger','id'),
    ('hashcoin_ledger','user_id'),
    ('hashcoin_ledger','amount'),
    ('hashcoin_ledger','kind'),
    ('hashcoin_ledger','reference'),
    ('hashcoin_ledger','--'),
    ('hashcoin_ledger','note'),
    ('hashcoin_ledger','created_at'),
    ('funding_pools','id'),
    ('funding_pools','name'),
    ('funding_pools','source'),
    ('funding_pools','funded_usd'),
    ('funding_pools','--'),
    ('funding_pools','created_at'),
    ('withdrawal_config','id'),
    ('withdrawal_config','enabled'),
    ('withdrawal_config','min_amount_usd'),
    ('withdrawal_config','updated_at'),
    ('withdrawals','id'),
    ('withdrawals','user_id'),
    ('withdrawals','amount'),
    ('withdrawals','method'),
    ('withdrawals','bank_name'),
    ('withdrawals','account_number'),
    ('withdrawals','account_name'),
    ('withdrawals','status'),
    ('withdrawals','reference'),
    ('withdrawals','provider_reference'),
    ('withdrawals','failure_reason'),
    ('withdrawals','requested_at'),
    ('withdrawals','updated_at'),
    ('withdrawals','completed_at'),
    ('withdrawals','payout_currency'),
    ('withdrawals','fx_quote_id'),
    ('withdrawals','fx_rate'),
    ('withdrawals','fee_amount'),
    ('withdrawals','payout_amount'),
    ('withdrawals','settled_amount'),
    ('withdrawals','settled_rate'),
    ('withdrawals','reviewed_by'),
    ('withdrawals','reviewed_at'),
    ('cash_ledger','id'),
    ('cash_ledger','user_id'),
    ('cash_ledger','account'),
    ('cash_ledger','amount'),
    ('cash_ledger','source'),
    ('cash_ledger','pool_id'),
    ('cash_ledger','withdrawal_id'),
    ('cash_ledger','reference'),
    ('cash_ledger','note'),
    ('cash_ledger','created_at'),
    ('audit_logs','id'),
    ('audit_logs','actor_id'),
    ('audit_logs','action'),
    ('audit_logs','table_name'),
    ('audit_logs','row_pk'),
    ('audit_logs','old_data'),
    ('audit_logs','new_data'),
    ('audit_logs','created_at'),
    ('supported_currencies','code'),
    ('supported_currencies','name'),
    ('supported_currencies','enabled'),
    ('fx_quotes','id'),
    ('fx_quotes','base_currency'),
    ('fx_quotes','quote_currency'),
    ('fx_quotes','rate'),
    ('fx_quotes','fee_quote'),
    ('fx_quotes','provider'),
    ('fx_quotes','fetched_at'),
    ('fx_quotes','expires_at'),
    ('reward_campaigns','id'),
    ('reward_campaigns','kind'),
    ('reward_campaigns','title'),
    ('reward_campaigns','description'),
    ('reward_campaigns','reward_hsc'),
    ('reward_campaigns','period'),
    ('reward_campaigns','requires_review'),
    ('reward_campaigns','--'),
    ('reward_campaigns','starts_at'),
    ('reward_campaigns','ends_at'),
    ('reward_campaigns','created_at'),
    ('reward_campaigns','category'),
    ('reward_campaigns','boost_multiplier'),
    ('reward_claims','id'),
    ('reward_claims','user_id'),
    ('reward_claims','campaign_id'),
    ('reward_claims','period_key'),
    ('reward_claims','amount'),
    ('reward_claims','status'),
    ('reward_claims','created_at'),
    ('referral_config','id'),
    ('referral_config','enabled'),
    ('referral_config','reward_hsc'),
    ('referral_config','updated_at'),
    ('referral_config','initialized'),
    ('referral_rewards','id'),
    ('referral_rewards','referrer_id'),
    ('referral_rewards','referred_id'),
    ('referral_rewards','amount'),
    ('referral_rewards','created_at'),
    ('referral_rewards','welcome_amount'),
    ('referral_rewards','status'),
    ('referral_rewards','qualified_at'),
    ('competitions','id'),
    ('competitions','title'),
    ('competitions','description'),
    ('competitions','rules'),
    ('competitions','metric'),
    ('competitions','starts_at'),
    ('competitions','ends_at'),
    ('competitions','prize_text'),
    ('competitions','is_published'),
    ('competitions','created_at'),
    ('competitions','prize_type'),
    ('competitions','prize_hsc_total'),
    ('competitions','prize_cash_total'),
    ('competitions','prize_pool_id'),
    ('competitions','eligibility'),
    ('competitions','entry_conditions'),
    ('competitions','distribution_date'),
    ('competitions','approved_by'),
    ('competitions','approved_at'),
    ('competition_entries','competition_id'),
    ('competition_entries','user_id'),
    ('competition_entries','joined_at'),
    ('reward_settings','key'),
    ('reward_settings','value'),
    ('reward_settings','description'),
    ('reward_settings','updated_at'),
    ('checkin_state','user_id'),
    ('checkin_state','streak'),
    ('checkin_state','best'),
    ('checkin_state','last_date'),
    ('task_submissions','id'),
    ('task_submissions','user_id'),
    ('task_submissions','campaign_id'),
    ('task_submissions','evidence_text'),
    ('task_submissions','evidence_url'),
    ('task_submissions','status'),
    ('task_submissions','reject_reason'),
    ('task_submissions','reviewed_by'),
    ('task_submissions','reviewed_at'),
    ('task_submissions','created_at'),
    ('fraud_salt','id'),
    ('fraud_salt','salt'),
    ('device_signals','id'),
    ('device_signals','user_id'),
    ('device_signals','fp_hash'),
    ('device_signals','ip_hash'),
    ('device_signals','first_seen'),
    ('device_signals','last_seen'),
    ('risk_scores','user_id'),
    ('risk_scores','score'),
    ('risk_scores','reasons'),
    ('risk_scores','updated_at'),
    ('fraud_flags','id'),
    ('fraud_flags','user_id'),
    ('fraud_flags','kind'),
    ('fraud_flags','severity'),
    ('fraud_flags','details'),
    ('fraud_flags','status'),
    ('fraud_flags','created_at'),
    ('fraud_flags','reviewed_by'),
    ('fraud_flags','reviewed_at'),
    ('fraud_flags','decision_note'),
    ('competition_prizes','competition_id'),
    ('competition_prizes','rank'),
    ('competition_prizes','amount'),
    ('prize_awards','id'),
    ('prize_awards','competition_id'),
    ('prize_awards','user_id'),
    ('prize_awards','rank'),
    ('prize_awards','prize_type'),
    ('prize_awards','amount'),
    ('prize_awards','status'),
    ('prize_awards','reference'),
    ('prize_awards','created_at'),
    ('prize_awards','approved_by'),
    ('prize_awards','approved_at'),
    ('payment_config','id'),
    ('payment_config','enabled'),
    ('payment_config','charge_currency'),
    ('membership_plan_prices','plan_id'),
    ('membership_plan_prices','currency'),
    ('membership_plan_prices','amount_minor'),
    ('membership_plan_prices','is_active'),
    ('payments','id'),
    ('payments','user_id'),
    ('payments','plan_id'),
    ('payments','provider'),
    ('payments','reference'),
    ('payments','currency'),
    ('payments','amount_minor'),
    ('payments','status'),
    ('payments','provider_payload'),
    ('payments','membership_id'),
    ('payments','created_at'),
    ('payments','paid_at'),
    ('webhook_events','id'),
    ('webhook_events','provider'),
    ('webhook_events','event'),
    ('webhook_events','reference'),
    ('webhook_events','payload'),
    ('webhook_events','received_at'),
    ('notifications','id'),
    ('notifications','user_id'),
    ('notifications','kind'),
    ('notifications','title'),
    ('notifications','body'),
    ('notifications','is_read'),
    ('notifications','created_at'),
    ('kyc_submissions','id'),
    ('kyc_submissions','user_id'),
    ('kyc_submissions','legal_name'),
    ('kyc_submissions','id_type'),
    ('kyc_submissions','id_last4'),
    ('kyc_submissions','document_path'),
    ('kyc_submissions','selfie_path'),
    ('kyc_submissions','status'),
    ('kyc_submissions','reject_reason'),
    ('kyc_submissions','provider'),
    ('kyc_submissions','provider_reference'),
    ('kyc_submissions','reviewed_by'),
    ('kyc_submissions','reviewed_at'),
    ('kyc_submissions','created_at'),
    ('pool_funding_log','id'),
    ('pool_funding_log','pool_id'),
    ('pool_funding_log','amount_usd'),
    ('pool_funding_log','note'),
    ('pool_funding_log','created_by'),
    ('pool_funding_log','created_at'),
    ('mining_multipliers','id'),
    ('mining_multipliers','user_id'),
    ('mining_multipliers','multiplier'),
    ('mining_multipliers','source'),
    ('mining_multipliers','source_ref'),
    ('mining_multipliers','reason'),
    ('mining_multipliers','starts_at'),
    ('mining_multipliers','ends_at'),
    ('mining_multipliers','status'),
    ('mining_multipliers','granted_by'),
    ('mining_multipliers','revoked_by'),
    ('mining_multipliers','revoked_at'),
    ('mining_multipliers','created_at')
    ) v(t,c)
  union all
  select 'function', f, case when to_regprocedure('public.'||f) is not null then 'OK' else 'MISSING' end, null
    from unnest(array['_boosted_seconds(uuid,timestamptz,timestamptz)','_close_if_due(uuid)','_close_session(uuid,timestamptz)','_competition_ranking(uuid)','_credit_session(uuid,boolean)','_expire_user_memberships(uuid)','_grant_boost(uuid,numeric,text,text,text,uuid)','_maintain_user(uuid)','_notify(uuid,text,text,text)','_pay_referral(uuid,uuid,numeric,numeric)','_refresh_risk(uuid)','_session_accrual(public.mining_sessions,timestamptz)','_settle_session(uuid)','_start_session(uuid,timestamptz,text)','admin_approve_award(uuid)','admin_approve_competition(uuid)','admin_broadcast(text,text)','admin_create_awards(uuid)','admin_create_pool(text,text)','admin_fraud_queue()','admin_fund_pool(uuid,numeric,text)','admin_grant_multiplier(uuid,numeric,text)','admin_overview()','admin_pending_kyc()','admin_pending_submissions()','admin_release_referral(uuid)','admin_resolve_flag(uuid,text,text)','admin_review_kyc(uuid,boolean,text)','admin_review_submission(uuid,boolean,text)','admin_revoke_multiplier(uuid,text)','admin_set_account_status(uuid,text,text)','admin_set_role(uuid,text)','admin_withdrawal_action(uuid,text,text)','block_ledger_changes()','claim_mining()','claim_reward(uuid)','competition_leaderboard(uuid)','daily_checkin()','display_name(text)','give_free_membership()','guard_competition_publish()','handle_new_user()','is_staff(text[])','join_competition(uuid)','log_config_change()','maintain_all_mining()','mark_notifications_read()','mark_payment_failed(text,jsonb)','mark_withdrawal_processing(uuid,text)','membership_schedule()','my_mining()','my_referral_count()','my_referrals()','record_signal(text)','referral_after_session()','request_withdrawal(numeric,text,text,text,uuid)','server_time()','set_mining_mode(text)','set_updated_at()','settle_expired_mining()','settle_payment(text,bigint,text,jsonb)','settle_withdrawal(text,text,numeric,numeric)','start_mining()','stop_mining()','submit_kyc(text,text,text,text,text)','submit_task(uuid,text,text)','trg_notify_ledger()','trg_notify_payment()','trg_notify_submission()','trg_notify_withdrawal()','validate_campaign_reward()']) f
  union all
  select 'enum type', t, case when to_regtype('public.'||t) is not null then 'OK' else 'MISSING' end, null from unnest(array['app_role','account_status']) t
  union all
  select 'trigger', t, case when exists (select 1 from pg_trigger g where g.tgname = t and not g.tgisinternal) then 'OK' else 'MISSING' end, null
    from unnest(array['audit_competition_prizes','audit_competitions','audit_membership_plan_prices','audit_membership_plans','audit_mining_config','audit_no_change','audit_payment_config','audit_referral_config','audit_reward_campaigns','audit_reward_settings','audit_supported_currencies','audit_withdrawal_config','campaign_reward_check','cash_ledger_no_truncate','cash_ledger_no_update','competition_publish_guard','ledger_no_truncate','ledger_no_update','mining_config_touch','mining_referral','notify_ledger','notify_payment','notify_submission','notify_withdrawal','on_auth_user_created','pool_log_no_change','profile_free_membership','profiles_updated_at','referral_config_touch','reward_settings_touch','withdrawal_config_touch']) t
  union all
  select 'row level security', t, case when to_regclass('public.'||t) is null then 'MISSING'
      when (select c.relrowsecurity from pg_class c where c.oid = to_regclass('public.'||t)) then 'OK' else 'FAIL' end, 'RLS must be on'
    from unnest(array['audit_logs','cash_ledger','checkin_state','competition_entries','competition_prizes','competitions','device_signals','fraud_flags','fraud_salt','funding_pools','fx_quotes','hashcoin_ledger','kyc_submissions','membership_plan_prices','membership_plans','memberships','mining_config','mining_multipliers','mining_sessions','notifications','payment_config','payments','pool_funding_log','prize_awards','profiles','referral_config','referral_rewards','reward_campaigns','reward_claims','reward_settings','risk_scores','supported_currencies','task_submissions','webhook_events','withdrawal_config','withdrawals']) t
  union all
  select 'policy', v.s||'.'||v.t||' / '||v.p, case when exists (select 1 from pg_policies pp where pp.schemaname=v.s and pp.tablename=v.t and pp.policyname=v.p) then 'OK' else 'MISSING' end, null
    from (values
    ('public','audit_logs','staff_read'),
    ('public','cash_ledger','cash_own'),
    ('public','cash_ledger','staff_read'),
    ('public','checkin_state','ck_own'),
    ('public','checkin_state','staff_read'),
    ('public','competition_entries','ent_own'),
    ('public','competition_prizes','cprz_read'),
    ('public','competition_prizes','staff_del'),
    ('public','competition_prizes','staff_ins'),
    ('public','competition_prizes','staff_read'),
    ('public','competition_prizes','staff_upd'),
    ('public','competitions','comp_read'),
    ('public','competitions','staff_ins'),
    ('public','competitions','staff_read'),
    ('public','competitions','staff_upd'),
    ('public','funding_pools','staff_read'),
    ('public','fx_quotes','fx_read'),
    ('public','hashcoin_ledger','ledger_own'),
    ('public','hashcoin_ledger','staff_read'),
    ('public','kyc_submissions','kyc_own'),
    ('public','kyc_submissions','staff_read'),
    ('public','membership_plan_prices','pp_read'),
    ('public','membership_plan_prices','staff_ins'),
    ('public','membership_plan_prices','staff_read'),
    ('public','membership_plan_prices','staff_upd'),
    ('public','membership_plans','plans_read'),
    ('public','membership_plans','staff_ins'),
    ('public','membership_plans','staff_read'),
    ('public','membership_plans','staff_upd'),
    ('public','memberships','memberships_own'),
    ('public','memberships','staff_read'),
    ('public','mining_config','config_read'),
    ('public','mining_config','staff_ins'),
    ('public','mining_config','staff_upd'),
    ('public','mining_multipliers','mm_own'),
    ('public','mining_multipliers','staff_read'),
    ('public','mining_sessions','sessions_own'),
    ('public','mining_sessions','staff_read'),
    ('public','notifications','notif_own'),
    ('public','payment_config','pc_read'),
    ('public','payment_config','staff_ins'),
    ('public','payment_config','staff_upd'),
    ('public','payments','pay_own'),
    ('public','payments','staff_read'),
    ('public','pool_funding_log','staff_read'),
    ('public','prize_awards','award_own'),
    ('public','prize_awards','staff_read'),
    ('public','profiles','profiles_select_own'),
    ('public','profiles','profiles_update_own'),
    ('public','profiles','staff_read'),
    ('public','referral_config','rcfg_read'),
    ('public','referral_config','staff_ins'),
    ('public','referral_config','staff_upd'),
    ('public','referral_rewards','rr_own'),
    ('public','referral_rewards','staff_read'),
    ('public','reward_campaigns','rc_read'),
    ('public','reward_campaigns','staff_ins'),
    ('public','reward_campaigns','staff_read'),
    ('public','reward_campaigns','staff_upd'),
    ('public','reward_claims','cl_own'),
    ('public','reward_settings','rs_read'),
    ('public','reward_settings','staff_ins'),
    ('public','reward_settings','staff_upd'),
    ('public','supported_currencies','cur_read'),
    ('public','supported_currencies','staff_ins'),
    ('public','supported_currencies','staff_upd'),
    ('public','task_submissions','staff_read'),
    ('public','task_submissions','ts_own'),
    ('public','withdrawal_config','staff_ins'),
    ('public','withdrawal_config','staff_upd'),
    ('public','withdrawal_config','wc_read'),
    ('public','withdrawals','staff_read'),
    ('public','withdrawals','wd_own'),
    ('storage','objects','kyc_obj_insert'),
    ('storage','objects','kyc_obj_read')
    ) v(s,t,p)
  union all
  select 'index', i, case when exists (select 1 from pg_indexes x where x.schemaname='public' and x.indexname=i) then 'OK' else 'MISSING' end, null from unnest(array['cash_ledger_user_idx','device_fp_idx','device_ip_idx','fraud_flags_open_idx','fx_quotes_latest_idx','ledger_user_idx','memberships_user_idx','mining_multipliers_ref_uq','mining_multipliers_user_idx','mining_sessions_user_idx','notifications_user_idx','one_active_membership','one_active_session','one_open_kyc','one_open_submission','payments_user_idx','profiles_referred_by_idx','profiles_verified_phone_uq','reward_claims_user_idx','withdrawals_provider_ref_uq','withdrawals_user_idx']) i
  union all
  select 'storage', 'bucket "kyc" exists and is private', case when exists (select 1 from storage.buckets where id='kyc' and public=false) then 'OK'
      when exists (select 1 from storage.buckets where id='kyc') then 'FAIL' else 'MISSING' end, 'identity documents must never be public'
  union all
  select 'storage', 'no public read policy on kyc files', case when exists (select 1 from pg_policies where schemaname='storage' and tablename='objects' and policyname in ('kyc_obj_insert','kyc_obj_read') and 'anon' = any(roles)) then 'FAIL' else 'OK' end, null
  union all
  select 'migration record', c, case when pg_temp.hc_q('select version from public.schema_migrations where version = ' || quote_literal(split_part(c,' ',1))) is not null then 'OK' else 'MISSING' end, 'run public.hc_migration_status() for details'
    from unnest(array['001 001_initial_schema.sql','002 002_user_profiles.sql','003 003_memberships.sql','004 004_hashmine_tables.sql','005 005_hashcoin_ledger.sql','006 006_wallet_transactions.sql','007 007_decisions_and_audit.sql','008 008_rewards_referrals_arena.sql','009 009_reward_rules_fraud_prizes.sql','010 010_payments_memberships.sql','011 011_admin_kyc_notifications.sql','012 012_usd_pricing_disable_naira.sql','013 013_mining_engine_multipliers.sql']) c
  union all
  -- SECURITY: these internal and payout functions must not be callable by members or the public
  select 'security: internal function', f, case when to_regprocedure('public.'||f) is null then 'MISSING'
      when has_function_privilege('anon', to_regprocedure('public.'||f), 'execute') or has_function_privilege('authenticated', to_regprocedure('public.'||f), 'execute') then 'FAIL' else 'OK' end, 'must be backend-only'
    from unnest(array['_boosted_seconds(uuid,timestamptz,timestamptz)','_close_if_due(uuid)','_close_session(uuid,timestamptz)','_competition_ranking(uuid)','_credit_session(uuid,boolean)','_expire_user_memberships(uuid)','_grant_boost(uuid,numeric,text,text,text,uuid)','_maintain_user(uuid)','_notify(uuid,text,text,text)','_pay_referral(uuid,uuid,numeric,numeric)','_refresh_risk(uuid)','_session_accrual(public.mining_sessions,timestamptz)','_settle_session(uuid)','_start_session(uuid,timestamptz,text)','maintain_all_mining()','mark_payment_failed(text,jsonb)','mark_withdrawal_processing(uuid,text)','referral_after_session()','settle_expired_mining()','settle_payment(text,bigint,text,jsonb)','settle_withdrawal(text,text,numeric,numeric)']) f
  union all
  select 'security: members cannot write', t, case when to_regclass('public.'||t) is null then 'MISSING'
      when has_table_privilege('authenticated', to_regclass('public.'||t), 'insert,update,delete') then 'FAIL' else 'OK' end, 'writes only through server functions'
    from unnest(array['hashcoin_ledger','cash_ledger','withdrawals','payments','webhook_events','funding_pools','pool_funding_log','audit_logs','fraud_flags','device_signals','risk_scores','kyc_submissions','notifications','prize_awards','task_submissions','mining_sessions','memberships','referral_rewards','reward_claims','checkin_state','mining_multipliers','competition_entries','schema_migrations']) t
  union all
  select 'security: anonymous visitors have no access', t, case when to_regclass('public.'||t) is null then 'MISSING'
      when has_table_privilege('anon', to_regclass('public.'||t), 'select,insert,update,delete') then 'FAIL' else 'OK' end, null
    from unnest(array['profiles','memberships','mining_config','mining_sessions','hashcoin_ledger','funding_pools','withdrawal_config','withdrawals','cash_ledger','audit_logs','supported_currencies','fx_quotes','reward_campaigns','reward_claims','referral_config','referral_rewards','competitions','competition_entries','reward_settings','checkin_state','task_submissions','fraud_salt','device_signals','risk_scores','fraud_flags','competition_prizes','prize_awards','payment_config','membership_plan_prices','payments','webhook_events','notifications','kyc_submissions','pool_funding_log','mining_multipliers']) t
  union all
  select 'security: protected profile column', c, case when to_regclass('public.profiles') is null then 'MISSING'
      when not exists (select 1 from information_schema.columns ic where ic.table_schema='public' and ic.table_name='profiles' and ic.column_name=c) then 'MISSING'
      when has_column_privilege('authenticated', to_regclass('public.profiles'), c, 'update') then 'FAIL' else 'OK' end, 'members must not edit this'
    from unnest(array['role','status','kyc_status','referral_code','referred_by','email','mining_mode','phone_verified']) c
  union all
  select 'security: is_staff', 'is_staff(text[]) is a role-exact check', case when to_regprocedure('public.is_staff(text[])') is null then 'MISSING'
      when pg_get_functiondef(to_regprocedure('public.is_staff(text[])')) ilike '%role::text = any(p_roles)%' and pg_get_functiondef(to_regprocedure('public.is_staff(text[])')) ilike '%status = ''active''%' then 'OK' else 'FAIL' end, 'no role inherits another role'
  union all
  select 'conflict', p, case when exists (select 1 from pg_proc x join pg_namespace n on n.oid=x.pronamespace where n.nspname='public' and x.proname=p) then 'CONFLICT' else 'OK' end, 'belongs to the abandoned duplicate 011 draft; should not exist'
    from unnest(array['mark_withdrawal_paid','admin_update_withdrawal','admin_set_setting','admin_update_mining','admin_update_withdrawal_config','admin_update_payment_config','admin_update_plan','admin_save_campaign','admin_toggle_campaign','admin_create_competition','admin_set_published','_audit','trg_notify']) p
  union all
  select 'data', 'membership plan '||v.id||' '||v.n||': price $'||v.price||', HashPower '||v.hp,
      case when pg_temp.hc_q('select 1 from public.membership_plans where id='||v.id||' and price_usd='||v.price||' and hash_power='||v.hp) is not null then 'OK'
           when to_regclass('public.membership_plans') is null then 'MISSING' else 'CHECK' end, 'approved schedule'
    from (values
    (1,'Free Cloud',0,1),\n    (2,'Starter Cloud',10,10),\n    (3,'Bronze Cloud',25,30),\n    (4,'Silver Cloud',50,75),\n    (5,'Gold Cloud',100,150),\n    (6,'Diamond Cloud',200,300)
    ) v(id,n,price,hp)
  union all
  select 'data', 'reward setting '||k, case when pg_temp.hc_q('select 1 from public.reward_settings where key='||quote_literal(k)) is not null then 'OK' else 'MISSING' end, null from unnest(array['checkin_daily','checkin_bonus_7','checkin_bonus_30','task_simple','task_educational','challenge_min','challenge_max','promo_min','promo_max','referral_referrer','referral_welcome','referral_daily_cap','risk_flag_threshold','risk_device_limit','risk_ip_limit','boost_2x_hours','boost_3x_hours']) k
  union all
  select 'data', 'mining_config row exists', case when pg_temp.hc_q('select 1 from public.mining_config where id=1') is not null then 'OK' else 'MISSING' end, null
  union all
  select 'data', 'base rate is 0.01 HSC per HP per hour', case when pg_temp.hc_q('select 1 from public.mining_config where id=1 and reward_per_hp_hour=0.01') is not null then 'OK' else 'CHECK' end, 'editable in the admin page'
  union all
  select 'data', 'minimum withdrawal is $20', case when pg_temp.hc_q('select 1 from public.withdrawal_config where id=1 and min_amount_usd=20') is not null then 'OK' else 'CHECK' end, null
  union all
  select 'launch switch', 'mining enabled', 'INFO', coalesce(pg_temp.hc_q('select enabled::text from public.mining_config where id=1'),'unknown')||'  (false = closed, as approved)'
  union all
  select 'launch switch', 'withdrawals open', 'INFO', coalesce(pg_temp.hc_q('select enabled::text from public.withdrawal_config where id=1'),'unknown')||'  (false = closed, as approved)'
  union all
  select 'launch switch', 'old Naira / Paystack payments enabled', case when pg_temp.hc_q('select enabled::text from public.payment_config where id=1') = 'true' then 'FAIL' else 'OK' end, 'must stay off'
  union all
  select 'app readiness', 'my_mining() exists (what the dashboard warning tests)', case when to_regprocedure('public.my_mining()') is not null then 'OK' else 'MISSING' end, 'missing = migration 013 not applied'
  union all
  select 'app readiness', 'mining_config readable (what the dashboard warning tests)', case when pg_temp.hc_q('select 1 from public.mining_config where id=1') is not null then 'OK' else 'MISSING' end, null
  union all
  select 'app readiness', 'every member has an active membership row', case when to_regclass('public.memberships') is null then 'MISSING'
      when pg_temp.hc_q('select count(*)::text from public.profiles p where not exists (select 1 from public.memberships m where m.user_id=p.id and m.status=''active'')') = '0' then 'OK' else 'FAIL' end, 'migration 003 back-fills Free Cloud for existing members'
), results as (select * from checks)
select * from (
  select 0 as ord, 'SUMMARY' as section, 'problems found (MISSING, FAIL, CONFLICT or CHECK)' as object,
         (count(*) filter (where status in ('MISSING','FAIL','CONFLICT','CHECK')))::text as status, count(*)::text||' checks run' as detail from results
  union all select 1, section, object, status, detail from results where status <> 'OK'
  union all select 2, section, object, status, detail from results where status = 'OK'
) q order by ord, section, object;
