-- Routely M002 verification (identity, profiles, authorization, security audit).
-- Plain SQL assertions (no pgTAP dependency); any failure raises an exception.
-- Apply migrations through 20261129090000_m002_identity_authorization_audit.sql first, then run this file as
-- the migration owner (`postgres`) against a LOCAL, THROWAWAY Supabase stack only:
--   PGOPTIONS="-c routely.verify_mode=supabase" psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/m002_security_verification.sql
-- M002 depends on Supabase Auth (auth.users, auth.uid()), so only supabase mode exists; any other value fails.
--
-- Everything runs in one transaction that is rolled back: fixture Auth users, memberships, audit rows and the
-- temporary role-membership/grant statements used to assume roles disappear with it. Every required check
-- prints one "ROUTELY_CHECK|<id>|PASS" line; CI requires each id and fails on SKIP/SKIPPED/FAILED.
-- Caller identity is simulated the way PostgREST does it: SET LOCAL ROLE plus request.jwt.claims. Every call
-- carries FORGED role/app_metadata claims (administrator) to prove that claims never confer authority.
-- Nothing here connects to, or is meant for, a hosted project.

begin;

create function pg_temp.assert(cond boolean, msg text) returns void
language plpgsql as $$
begin
  if cond is not true then
    raise exception 'M002 verification failed: %', msg;
  end if;
end;
$$;

create function pg_temp.assert_fails(stmt text, expected_state text, expected_constraint text,
                                     msg_like text, label text) returns void
language plpgsql as $$
declare
  got_state text;
  got_constraint text;
  got_msg text;
begin
  begin
    execute stmt;
  exception when others then
    get stacked diagnostics got_constraint = constraint_name, got_msg = message_text;
    got_state := sqlstate;
    if got_state is distinct from expected_state then
      raise exception 'M002 verification failed: % (expected SQLSTATE %, got % : %)', label, expected_state, got_state, got_msg;
    end if;
    if expected_constraint is not null and got_constraint is distinct from expected_constraint then
      raise exception 'M002 verification failed: % (expected constraint %, got % : %)', label, expected_constraint, got_constraint, got_msg;
    end if;
    if msg_like is not null and got_msg not like msg_like then
      raise exception 'M002 verification failed: % (message % does not match %)', label, got_msg, msg_like;
    end if;
    return;
  end;
  raise exception 'M002 verification failed: % (statement succeeded)', label;
end;
$$;

create function pg_temp.check_result(check_id text, status text) returns void
language plpgsql as $$
begin
  raise notice 'ROUTELY_CHECK|%|%', check_id, status;
end;
$$;

create function pg_temp.roles7() returns text[] language sql as $$
  select array['anon', 'authenticated', 'service_role', 'payments_worker', 'webhook_ingest',
               'reconciliation_worker', 'notification_worker']
$$;

create function pg_temp.m002_tables() returns text[] language sql as $$
  select array['core.roles', 'core.permissions', 'core.role_permissions', 'audit.retention_classes', 'core.profiles',
               'core.profile_contact_points', 'core.account_status_events', 'core.user_role_memberships',
               'core.role_selection_preferences', 'core.admin_bootstrap_records', 'core.internal_staff_memberships',
               'core.membership_authorization_events', 'audit.stream_cursors', 'audit.audit_logs',
               'audit.audit_export_outbox']
$$;

create function pg_temp.public_commands() returns text[] language sql as $$
  select array['get_my_profile', 'update_my_profile', 'get_my_access', 'set_my_role_preference',
               'request_role_membership', 'staff_decide_role_membership', 'staff_restrict_role_membership',
               'staff_set_account_status', 'staff_grant_membership', 'staff_approve_membership',
               'staff_revoke_membership', 'staff_get_profile', 'get_reference_delivery_statuses',
               'get_reference_currencies']
$$;

-- 0. Mode and roles. Supabase mode only.
do $mode$
declare
  r text;
begin
  if coalesce(current_setting('routely.verify_mode', true), '') <> 'supabase' then
    raise exception 'M002 verification: set routely.verify_mode to ''supabase''. M002 depends on Supabase Auth and has no plain-PostgreSQL mode.';
  end if;
  foreach r in array pg_temp.roles7() loop
    perform pg_temp.assert(exists (select 1 from pg_roles where rolname = r), 'required role ' || r || ' is missing');
  end loop;
  perform pg_temp.assert(current_user = 'postgres', 'expected migration owner postgres, running as ' || current_user);
  perform pg_temp.assert((select rolsuper or rolbypassrls from pg_roles where rolname = current_user),
    'the owner must bypass RLS: forced RLS has no policies and the SECURITY DEFINER commands depend on it');
  perform pg_temp.assert((select rolbypassrls from pg_roles where rolname = 'service_role'), 'service_role is expected to have BYPASSRLS');
  perform pg_temp.assert(to_regclass('auth.users') is not null and to_regprocedure('auth.uid()') is not null, 'Supabase Auth objects are missing');
  perform pg_temp.check_result('m002_mode_supabase', 'PASS');
end
$mode$;

-- Make every test role assumable (SET option) by the session user. Rolled back with the transaction.
do $assume$
declare
  r text;
begin
  foreach r in array pg_temp.roles7() loop
    if not pg_has_role(session_user, r, 'SET') then
      begin
        execute format('grant %I to %I with set true', r, session_user);
      exception when others then
        raise exception 'M002 verification failed: cannot assume role % (%)', r, sqlerrm;
      end;
    end if;
    perform pg_temp.assert(pg_has_role(session_user, r, 'SET'), 'role ' || r || ' cannot be assumed');
  end loop;
end
$assume$;

-- Fixtures and caller simulation ---------------------------------------------------------------------
create temp table m002_ctx (k text primary key, v uuid not null);

create function pg_temp.u(k text) returns uuid language sql as $$
  select v from pg_temp.m002_ctx where m002_ctx.k = u.k
$$;

create function pg_temp.mk_user(k text, p_email text, p_phone text, p_email_ok boolean, p_phone_ok boolean,
                                p_anon boolean default false) returns uuid language plpgsql as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (id, aud, role, email, phone, email_confirmed_at, phone_confirmed_at, is_anonymous)
  values (v_id, 'authenticated', 'authenticated', p_email, p_phone,
          case when p_email_ok then now() end, case when p_phone_ok then now() end, p_anon);
  insert into pg_temp.m002_ctx values (k, v_id);
  return v_id;
end;
$$;

-- Runs a statement as a database role with a simulated JWT. Returns the result text, or
-- 'ERR:<sqlstate>:<message>'. p_raw runs the statement as-is (DML); otherwise it is wrapped in SELECT (...)::text.
create function pg_temp.call_as(p_user uuid, p_role text, p_stmt text, p_raw boolean default false)
returns text language plpgsql as $$
declare
  v_res text;
  v_msg text;
begin
  perform set_config('request.jwt.claims', json_build_object(
    'sub', p_user, 'role', 'service_role',
    'app_metadata', json_build_object('role', 'administrator', 'roles', json_build_array('administrator', 'agent')),
    'user_metadata', json_build_object('role', 'administrator'))::text, true);
  perform set_config('request.jwt.claim.sub', coalesce(p_user::text, ''), true);
  execute format('set local role %I', p_role);
  begin
    if p_raw then
      execute p_stmt into v_res;
    else
      execute 'select (' || p_stmt || ')::text' into v_res;
    end if;
  exception when others then
    get stacked diagnostics v_msg = message_text;
    v_res := 'ERR:' || sqlstate || ':' || v_msg;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  return coalesce(v_res, 'NULL');
end;
$$;

create function pg_temp.expect(res text, state text, label text) returns void language plpgsql as $$
begin
  if res is null or res not like ('ERR:' || state || ':%') then
    raise exception 'M002 verification failed: % (expected SQLSTATE %, got %)', label, state, res;
  end if;
end;
$$;

create function pg_temp.expect_ok(res text, label text) returns void language plpgsql as $$
begin
  if res is null or res like 'ERR:%' then
    raise exception 'M002 verification failed: % (unexpected %)', label, res;
  end if;
end;
$$;

create function pg_temp.hs(k text, perm text) returns boolean language sql as $$
  select private.has_staff_permission(pg_temp.u(k), perm)
$$;

create function pg_temp.hr(k text, role_code text) returns boolean language sql as $$
  select private.has_role_membership(pg_temp.u(k), role_code)
$$;

-- Function EXECUTE detector over the seven Routely schemas, for PUBLIC and every non-owner role.
create function pg_temp.exec_offenders() returns text language sql as $$
  select coalesce(string_agg(p.oid::regprocedure::text || ' -> ' || g.grantee, ', '), '')
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   cross join lateral (select 'PUBLIC' as grantee
                       union all select unnest(pg_temp.roles7())) g
   where n.nspname in ('core', 'fleet', 'dispatch', 'finance', 'ops', 'audit', 'private')
     and ((g.grantee = 'PUBLIC'
           and (p.proacl is null
                or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0 and a.privilege_type = 'EXECUTE')))
          or (g.grantee <> 'PUBLIC' and has_function_privilege(g.grantee, p.oid, 'EXECUTE')))
$$;

-- The 14 public commands: only `authenticated` may execute; nobody else, including PUBLIC.
create function pg_temp.public_offenders() returns text language sql as $$
  select coalesce(string_agg(p.oid::regprocedure::text || ' -> ' || g.grantee, ', '), '')
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   cross join lateral (select 'PUBLIC' as grantee
                       union all select unnest(pg_temp.roles7())) g
   where n.nspname = 'public' and p.proname = any (pg_temp.public_commands())
     and ((g.grantee = 'PUBLIC'
           and (p.proacl is null
                or exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0 and a.privilege_type = 'EXECUTE')))
          or (g.grantee not in ('PUBLIC', 'authenticated') and has_function_privilege(g.grantee, p.oid, 'EXECUTE')))
$$;

-- SECURITY DEFINER functions must pin an empty search_path; in the seven schemas the only definer is the Auth trigger.
create function pg_temp.definer_offenders() returns text language sql as $$
  select coalesce(string_agg(p.oid::regprocedure::text, ', '), '')
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where p.prosecdef
     and (n.nspname in ('core', 'fleet', 'dispatch', 'finance', 'ops', 'audit', 'private')
          or (n.nspname = 'public' and p.proname = any (pg_temp.public_commands())))
     and (not exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) c where c ~ '^search_path=(""|'''')?$')
          or (n.nspname <> 'public' and p.oid::regprocedure::text <> 'private.sync_auth_identity()'))
$$;

-- 1. Objects, ownership, RLS, no policies, no grants, Auth triggers.
do $objects$
declare
  t text;
begin
  foreach t in array pg_temp.m002_tables() loop
    perform pg_temp.assert(to_regclass(t) is not null, 'table ' || t || ' exists');
    perform pg_temp.assert((select c.relrowsecurity and c.relforcerowsecurity from pg_class c where c.oid = t::regclass),
      t || ' has RLS enabled and forced');
    perform pg_temp.assert(pg_get_userbyid((select relowner from pg_class where oid = t::regclass)) = current_user,
      t || ' is owned by the migration owner');
    perform pg_temp.assert(not exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
                                        where c.oid = t::regclass and a.grantee <> c.relowner),
      t || ' has no table grants to any other role');
    perform pg_temp.assert(not exists (select 1 from pg_attribute a where a.attrelid = t::regclass and a.attacl is not null),
      t || ' has no column grants');
    perform pg_temp.assert(not exists (select 1 from pg_policies p where p.schemaname || '.' || p.tablename = t),
      t || ' has no RLS policies (default deny)');
  end loop;
  perform pg_temp.assert(not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                                      where n.nspname in ('core', 'audit') and c.relkind in ('v', 'm')),
    'no views exist in core or audit (narrow reads are functions)');
  perform pg_temp.assert((select count(*) from pg_trigger g join pg_proc p on p.oid = g.tgfoid
                           join pg_namespace n on n.oid = p.pronamespace
                          where g.tgrelid = 'auth.users'::regclass and not g.tgisinternal
                            and n.nspname = 'private' and p.proname = 'sync_auth_identity' and g.tgenabled = 'O') = 2,
    'exactly the two Routely Auth triggers are installed and enabled on auth.users');
  perform pg_temp.assert((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                           where n.nspname = 'public' and p.proname = any (pg_temp.public_commands())) = 14,
    'the 14 public commands exist exactly once');
  perform pg_temp.assert(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                                      where n.nspname = 'public' and p.proname = any (pg_temp.public_commands())
                                        and pg_get_userbyid(p.proowner) <> current_user),
    'public commands are owned by the migration owner');
  perform pg_temp.assert((select count(*) from core.roles) = 6 and (select count(*) from core.permissions) = 6,
    'provisional catalogue has 6 roles and 6 permissions');
  perform pg_temp.assert(not exists (select 1 from core.role_permissions rp join core.roles r on r.id = rp.role_id
                                      where r.code <> 'administrator'),
    'only administrator holds permissions in the seed (agent and operations hold none)');
  perform pg_temp.assert((select count(*) from core.role_permissions rp join core.roles r on r.id = rp.role_id
                           where r.code = 'administrator') = 6, 'administrator holds exactly the six provisional permissions');
  perform pg_temp.assert((select count(*) from audit.retention_classes) = 0, 'no retention class or period is invented');
  perform pg_temp.check_result('m002_objects_rls', 'PASS');
end
$objects$;

-- 2. Function EXECUTE, SECURITY DEFINER inventory and negative detector probes.
select pg_temp.assert(pg_temp.exec_offenders() = '',
  'no function in the seven Routely schemas is executable by PUBLIC, client or worker roles: ' || pg_temp.exec_offenders());
select pg_temp.assert(pg_temp.public_offenders() = '',
  'the 14 public commands are executable by authenticated only: ' || pg_temp.public_offenders());
select pg_temp.assert((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                        where n.nspname = 'public' and p.proname = any (pg_temp.public_commands())
                          and has_function_privilege('authenticated', p.oid, 'EXECUTE')) = 14,
  'authenticated can execute all 14 public commands');
select pg_temp.check_result('m002_function_exec_all_grantees', 'PASS');

select pg_temp.assert(pg_temp.definer_offenders() = '',
  'definer inventory: ' || pg_temp.definer_offenders());
select pg_temp.assert((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                        where p.prosecdef and n.nspname in ('core', 'fleet', 'dispatch', 'finance', 'ops', 'audit', 'private')) = 1,
  'exactly one SECURITY DEFINER function exists in the Routely schemas (the Auth trigger)');
select pg_temp.assert(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                                   where n.nspname = 'private' and not exists (
                                     select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) c where c ~ '^search_path=(""|'''')?$')
                                     and p.proname not in ('reject_mutation', 'set_updated_at')),
  'every M002 private function pins an empty search_path');
select pg_temp.check_result('m002_function_definer_inventory', 'PASS');

create function private.m002_probe_exec() returns int language sql set search_path = '' as 'select 1';
select pg_temp.assert(pg_temp.exec_offenders() like '%m002_probe_exec%PUBLIC%',
  'detector flags a new function that keeps default PUBLIC EXECUTE');
grant execute on function private.m002_probe_exec() to authenticated;
revoke all on function private.m002_probe_exec() from public;
select pg_temp.assert(pg_temp.exec_offenders() like '%m002_probe_exec%authenticated%',
  'detector flags an explicit client-role grant');
drop function private.m002_probe_exec();
select pg_temp.assert(pg_temp.exec_offenders() = '', 'detector is clean after the probe is dropped');
select pg_temp.check_result('m002_neg_function_exec_detected', 'PASS');

create function private.m002_probe_definer() returns int language sql security definer as 'select 1';
select pg_temp.assert(pg_temp.definer_offenders() like '%m002_probe_definer%',
  'detector flags a SECURITY DEFINER function without a fixed search_path');
drop function private.m002_probe_definer();
create function private.m002_probe_definer2() returns int language sql security definer set search_path = '' as 'select 1';
select pg_temp.assert(pg_temp.definer_offenders() like '%m002_probe_definer2%',
  'detector flags an unexpected SECURITY DEFINER function even with a fixed search_path');
drop function private.m002_probe_definer2();
select pg_temp.assert(pg_temp.definer_offenders() = '', 'definer detector is clean after probes are dropped');
select pg_temp.check_result('m002_neg_search_path_detected', 'PASS');

-- 3. Signup: profile, Customer membership, anonymous users, Auth linkage.
select pg_temp.mk_user('a', ' Admin.A@M002.test ', '+234 801 000 0001', true, true);
select pg_temp.mk_user('x', 'x@m002.test', '+2348010000002', true, true);
select pg_temp.mk_user('y', 'y@m002.test', '+2348010000003', true, true);
select pg_temp.mk_user('unv', 'unv@m002.test', '+2348010000004', false, false);
select pg_temp.mk_user('anon', null, null, false, false, true);
do $signup$
begin
  perform pg_temp.assert((select count(*) from core.profiles where id in (pg_temp.u('a'), pg_temp.u('x'), pg_temp.u('y'), pg_temp.u('unv'))) = 4,
    'a profile is created for each permanent Auth user');
  perform pg_temp.assert(not exists (select 1 from core.profiles where id = pg_temp.u('anon')), 'anonymous Auth users get no profile');
  perform pg_temp.assert((select account_status = 'active' from core.profiles where id = pg_temp.u('x')), 'new profile is active');
  perform pg_temp.assert(exists (select 1 from core.user_role_memberships m join core.roles r on r.id = m.role_id
                                  where m.profile_id = pg_temp.u('x') and r.code = 'customer' and m.status = 'approved'),
    'Customer membership is approved by trusted signup handling');
  perform pg_temp.assert((select count(*) from core.user_role_memberships where profile_id = pg_temp.u('x')) = 1,
    'signup creates no Rider, Owner or other membership');
  perform pg_temp.assert(not exists (select 1 from core.internal_staff_memberships where profile_id = pg_temp.u('x')),
    'signup creates no staff membership');
  perform pg_temp.assert(exists (select 1 from core.account_status_events where profile_id = pg_temp.u('x') and new_status = 'active' and actor_kind = 'system'),
    'signup records an account status event');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'profile.created' and resource_id = pg_temp.u('x') and actor_kind = 'system'),
    'signup is audited');
  perform pg_temp.assert(not pg_temp.hs('x', 'staff.membership.grant') and pg_temp.hr('x', 'customer') and not pg_temp.hr('x', 'rider'),
    'a fresh account holds Customer only and no staff permission');
  perform pg_temp.assert_fails(format('insert into core.profiles (id) values (%L)', pg_temp.u('x')), '23505', 'profiles_pkey', null,
    'a second profile for the same Auth identity is rejected');
  perform pg_temp.assert_fails(format('insert into core.profiles (id) values (%L)', gen_random_uuid()), '23503', 'profiles_auth_user_fkey', null,
    'a profile without an Auth identity is rejected');
  perform pg_temp.assert_fails(format('update core.profiles set id = %L where id = %L', gen_random_uuid(), pg_temp.u('x')), '23001', null, null,
    'a profile id cannot be changed');
  perform pg_temp.assert_fails(format('update core.profiles set account_status = %L where id = %L', 'deleted', pg_temp.u('x')), '23514', 'profiles_account_status_valid', null,
    'unapproved account statuses are rejected');
  -- Anonymous user becomes permanent: profile appears then.
  update auth.users set is_anonymous = false, email = 'anon@m002.test', email_confirmed_at = now() where id = pg_temp.u('anon');
  perform pg_temp.assert(exists (select 1 from core.profiles where id = pg_temp.u('anon')), 'a converted anonymous user gets a profile');
  perform pg_temp.check_result('m002_signup_profile', 'PASS');
end
$signup$;

-- 4. Contact points: normalisation, verification sync, replacement, uniqueness, privacy.
do $contacts$
declare
  v_old uuid;
begin
  perform pg_temp.assert((select value_normalized from core.profile_contact_points where profile_id = pg_temp.u('a') and kind = 'email' and is_current) = 'admin.a@m002.test',
    'email is trimmed and lower-cased');
  perform pg_temp.assert((select value_normalized from core.profile_contact_points where profile_id = pg_temp.u('a') and kind = 'phone' and is_current) = '+2348010000001',
    'phone is normalised to +digits');
  perform pg_temp.assert((select verified_at is not null from core.profile_contact_points where profile_id = pg_temp.u('a') and kind = 'phone' and is_current),
    'confirmed Auth phone mirrors as verified');
  perform pg_temp.assert(not exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('unv') and verified_at is not null),
    'unconfirmed Auth contacts are not verified');
  perform pg_temp.assert(not private.has_verified_contact(pg_temp.u('unv')), 'no verified contact for an unconfirmed account');
  -- Duplicate verified value on another profile (differently cased Auth email) is rejected, failing the Auth write.
  perform pg_temp.assert_fails($q$select pg_temp.mk_user('dup', 'X@M002.TEST', '+2348010000099', true, true)$q$, '23505',
    'profile_contact_points_verified_current_key', null, 'a verified contact value belongs to one profile only');
  -- Unverified duplicates are allowed (no ownership proven).
  perform pg_temp.mk_user('dup2', 'Unv@m002.test', '+2348010000098', false, false);
  -- Verification sync.
  update auth.users set email_confirmed_at = now() where id = pg_temp.u('unv') and email_confirmed_at is null;
  perform pg_temp.assert(exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'email' and is_current and verified_at is not null),
    'a later Auth confirmation marks the contact verified');
  -- Replacement keeps history and resets verification.
  select id into v_old from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'email' and is_current;
  update auth.users set email = 'unv.new@m002.test', email_confirmed_at = null where id = pg_temp.u('unv');
  perform pg_temp.assert((select count(*) from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'email') = 2,
    'changing an email supersedes the old row and keeps it as history');
  perform pg_temp.assert(exists (select 1 from core.profile_contact_points where id = v_old and not is_current and superseded_at is not null),
    'the superseded contact point is marked non-current');
  perform pg_temp.assert(exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'email' and is_current and verified_at is null),
    'a replaced contact is unverified until Auth confirms it');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'contact_point.replaced' and actor_kind = 'system'),
    'contact replacement is audited');
  perform pg_temp.assert_fails(format('update core.profile_contact_points set value_normalized = %L where id = %L', 'other@m002.test',
    (select id from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'email' and is_current)), '23001', null, null,
    'a contact value cannot be edited in place');
  perform pg_temp.assert_fails(format('update core.profile_contact_points set verified_at = now() where id = %L', v_old), '23001', null, null,
    'superseded contact rows are immutable');
  -- A value change without a new Auth confirmation must not inherit the old verification.
  update auth.users set email_confirmed_at = now() where id = pg_temp.u('unv');
  update auth.users set email = 'unv.stale@m002.test' where id = pg_temp.u('unv');
  perform pg_temp.assert(exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'email'
                                   and is_current and value_normalized = 'unv.stale@m002.test' and verified_at is null),
    'a changed value without a fresh confirmation is not mirrored as verified');
  -- Removal.
  update auth.users set phone = null, phone_confirmed_at = null where id = pg_temp.u('unv');
  perform pg_temp.assert(not exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('unv') and kind = 'phone' and is_current),
    'removing a phone leaves no current phone');
  -- Invalid values never become contacts and never block sign-up.
  perform pg_temp.mk_user('bad', 'not-an-email', 'abc', true, true);
  perform pg_temp.assert(exists (select 1 from core.profiles where id = pg_temp.u('bad')), 'sign-up still creates the profile');
  perform pg_temp.assert(not exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('bad')),
    'invalid contact values are not mirrored');
  perform pg_temp.assert(not private.has_verified_contact(pg_temp.u('bad')), 'an invalid contact is never a verified contact');
  perform pg_temp.assert_fails(format('insert into core.profile_contact_points (profile_id, kind, value_normalized) values (%L, %L, %L)',
    pg_temp.u('x'), 'email', 'Upper@m002.test'), '23514', 'profile_contact_points_value_format', null, 'non-normalised values are rejected');
  perform pg_temp.check_result('m002_contacts', 'PASS');
end
$contacts$;

-- 5. First-administrator bootstrap.
do $bootstrap$
declare
  r text;
  v_res text;
begin
  foreach r in array pg_temp.roles7() loop
    v_res := pg_temp.call_as(pg_temp.u('a'), r,
      format('private.bootstrap_first_administrator(%L, %L, %L, %L)', pg_temp.u('a'), 'operator one', 'CHG-0001', 'first administrator bootstrap'));
    perform pg_temp.expect(v_res, '42501', 'bootstrap is not callable by ' || r);
  end loop;
  perform pg_temp.assert(not exists (select 1 from core.admin_bootstrap_records), 'denied attempts leave no bootstrap record');
  perform pg_temp.assert_fails(format('select private.bootstrap_first_administrator(%L, %L, %L, %L)', pg_temp.u('bad'), 'operator one', 'CHG-0001', 'first administrator bootstrap'),
    '22023', null, null, 'an account without a verified contact cannot be bootstrapped');
  perform pg_temp.assert_fails(format('select private.bootstrap_first_administrator(%L, %L, %L, %L)', gen_random_uuid(), 'operator one', 'CHG-0001', 'first administrator bootstrap'),
    '22023', null, null, 'an unknown target cannot be bootstrapped');
  perform pg_temp.assert_fails(format('select private.bootstrap_first_administrator(%L, %L, %L, %L)', pg_temp.u('a'), 'op', 'CHG-0001', 'first administrator bootstrap'),
    '23514', 'admin_bootstrap_records_operator_valid', null, 'the operator identity is mandatory');
  perform pg_temp.assert_fails(format('select private.bootstrap_first_administrator(%L, %L, %L, %L)', pg_temp.u('a'), 'operator one', 'CHG-0001', 'short'),
    '23514', 'admin_bootstrap_records_reason_valid', null, 'a substantive reason is mandatory');
  perform pg_temp.assert(not exists (select 1 from core.admin_bootstrap_records) and not exists (select 1 from core.internal_staff_memberships),
    'failed attempts changed nothing');

  insert into pg_temp.m002_ctx values ('a_membership', private.bootstrap_first_administrator(pg_temp.u('a'), 'operator one', 'CHG-0001', 'first administrator bootstrap'));
  perform pg_temp.assert(pg_temp.hs('a', 'staff.membership.grant') and pg_temp.hs('a', 'account.status.change') and pg_temp.hs('a', 'profile.read_sensitive'),
    'the bootstrapped administrator holds the administrator permissions');
  perform pg_temp.assert(exists (select 1 from core.internal_staff_memberships m join core.admin_bootstrap_records b on b.id = m.bootstrap_record_id
                                  where m.profile_id = pg_temp.u('a') and m.status = 'active' and m.granted_by is null and m.second_approver is null),
    'the bootstrap membership is linked to its bootstrap record');
  perform pg_temp.assert((select operator_identifier = 'operator one' and authorization_reference = 'CHG-0001' and performed_by_db_role = 'postgres' from core.admin_bootstrap_records),
    'the operator, reference and database role are recorded');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'staff_membership.bootstrap' and actor_kind = 'operator' and actor_id is null),
    'bootstrap is audited with actor_kind operator');
  perform pg_temp.assert(exists (select 1 from core.membership_authorization_events where event_type = 'bootstrap_granted' and actor_kind = 'operator'),
    'bootstrap writes a membership event');
  perform pg_temp.assert_fails(format('select private.bootstrap_first_administrator(%L, %L, %L, %L)', pg_temp.u('x'), 'operator two', 'CHG-0002', 'second bootstrap attempt'),
    '55000', null, null, 'bootstrap cannot run twice');
  perform pg_temp.assert_fails(format('insert into core.admin_bootstrap_records (target_profile_id, operator_identifier, authorization_reference, reason) values (%L, %L, %L, %L)',
    pg_temp.u('x'), 'operator two', 'CHG-0002', 'a second record by hand'), '23505', 'admin_bootstrap_records_single_key', null,
    'a second bootstrap record cannot exist');
  perform pg_temp.assert_fails('update core.admin_bootstrap_records set reason = reason', '23001', null, null, 'bootstrap records are immutable');
  perform pg_temp.assert_fails('delete from core.admin_bootstrap_records', '23001', null, null, 'bootstrap records cannot be deleted');
  perform pg_temp.assert_fails(format('insert into core.internal_staff_memberships (profile_id, role_id, status, approved_at, bootstrap_record_id, reason) values (%L, (select id from core.roles where code = %L), %L, now(), (select id from core.admin_bootstrap_records), %L)',
    pg_temp.u('x'), 'operations', 'active', 'bootstrap misuse'), '23514', null, '%administrator%', 'the bootstrap link may only create an administrator');
  perform pg_temp.check_result('m002_bootstrap', 'PASS');
end
$bootstrap$;

-- 6. Cross-account isolation and forged claims.
do $cross$
declare
  v_res text;
begin
  v_res := pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.get_my_profile()');
  perform pg_temp.expect_ok(v_res, 'user reads their own profile');
  perform pg_temp.assert((v_res::jsonb ->> 'id') = pg_temp.u('x')::text, 'get_my_profile returns only the caller''s profile');
  perform pg_temp.assert(v_res::jsonb::text not like '%' || pg_temp.u('y')::text || '%' and v_res::jsonb::text not like '%y@m002.test%',
    'the caller''s profile contains nothing of another account');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.update_my_profile(''Ada'', null, null, ''en-NG'')'), 'user updates own profile');
  perform pg_temp.assert((select display_name from core.profiles where id = pg_temp.u('x')) = 'Ada', 'own profile update applied');
  perform pg_temp.assert((select display_name from core.profiles where id = pg_temp.u('y')) is null, 'other profiles are untouched');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.update_my_profile(''   '', null, null, null)'), '23514', 'blank names are rejected');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_get_profile(%L, %L)', pg_temp.u('y'), 'curiosity about someone')), '42501',
    'forged administrator claims do not allow reading another profile');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('y'), 'suspended', 'forged claim attempt')), '42501',
    'forged claims do not allow account status changes');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('x'), 'administrator', 'self grant attempt')), '42501',
    'a user cannot grant themselves staff authority');
  perform pg_temp.expect(pg_temp.call_as(null, 'authenticated', 'public.get_my_profile()'), '28000', 'a call without an authenticated identity is rejected');
  perform pg_temp.expect(pg_temp.call_as(gen_random_uuid(), 'authenticated', 'public.get_my_profile()'), '42501', 'a token for an unknown profile is rejected');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'anon', 'public.get_my_profile()'), '42501', 'anon cannot execute client commands');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'service_role', 'public.get_my_profile()'), '42501', 'service_role cannot execute client commands');
  perform pg_temp.check_result('m002_cross_account', 'PASS');
end
$cross$;

-- 7. Role selection never grants anything.
do $selection$
declare
  v_res text;
begin
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.set_my_role_preference(''rider'')'), '42501', 'selecting an unapproved role is refused');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.set_my_role_preference(''administrator'')'), '22023', 'a staff role cannot be selected');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.set_my_role_preference(''customer'')'), 'selecting an approved role is allowed');
  perform pg_temp.assert(exists (select 1 from core.role_selection_preferences where profile_id = pg_temp.u('x')), 'the preference is stored');
  -- Even a preference row for a role the user does not hold (written by the owner) confers nothing.
  update core.role_selection_preferences set role_id = (select id from core.roles where code = 'rider') where profile_id = pg_temp.u('x');
  perform pg_temp.assert(not pg_temp.hr('x', 'rider'), 'a stored Rider preference does not make the user a Rider');
  v_res := pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.get_my_access()');
  perform pg_temp.assert((v_res::jsonb -> 'customer_facing_roles') = '["customer"]'::jsonb and (v_res::jsonb -> 'staff_roles') = '[]'::jsonb,
    'get_my_access ignores the preference and reports only held roles');
  perform pg_temp.check_result('m002_role_selection', 'PASS');
end
$selection$;

-- 8. Customer-facing role lifecycle.
do $lifecycle$
declare
  v_m uuid;
  v_m2 uuid;
  v_res text;
begin
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.request_role_membership(''customer'')'), '22023', 'Customer cannot be requested');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.request_role_membership(''administrator'')'), '22023', 'staff roles cannot be requested');
  v_res := pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.request_role_membership(''rider'')');
  perform pg_temp.expect_ok(v_res, 'a Rider membership can be requested');
  v_m := v_res::uuid;
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.request_role_membership(''rider'')'), '23505', 'a duplicate live request is rejected');
  perform pg_temp.assert(not pg_temp.hr('x', 'rider'), 'a pending Rider membership grants nothing');
  perform pg_temp.assert(not (pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.get_my_access()')::jsonb -> 'customer_facing_roles') ? 'rider',
    'a pending role is not reported as held');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_m, 'approve', 'approving my own request')), '42501',
    'a user cannot approve their own request');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('y'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_m, 'approve', 'a peer approving')), '42501',
    'an ordinary user cannot approve another user''s request');
  perform pg_temp.assert_fails(format('update core.user_role_memberships set status = %L, status_changed_at = now() where id = %L', 'approved', v_m),
    '23514', null, '%decider%', 'the database refuses Rider approval without an identified decider');
  perform pg_temp.assert_fails(format('update core.user_role_memberships set status = %L, status_changed_at = now(), status_changed_by = profile_id where id = %L', 'approved', v_m),
    '23514', null, null, 'the database refuses Rider self-approval');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_m, 'approve', 'no')), '22023', 'a reason is mandatory');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_m, 'approve', 'verified rider documents offline')), 'an authorised staff member approves');
  perform pg_temp.assert(pg_temp.hr('x', 'rider') and pg_temp.hr('x', 'customer'), 'Rider and Customer coexist after approval');
  perform pg_temp.assert(not pg_temp.hr('x', 'motorcycle_owner'), 'roles are approved independently');
  perform pg_temp.assert(not pg_temp.hs('x', 'role_membership.decide'), 'a Rider membership confers no staff permission');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'role_membership.approved' and actor_id = pg_temp.u('a') and actor_kind = 'staff' and resource_id = v_m),
    'approval is audited with the staff actor');
  perform pg_temp.assert((select count(*) from core.membership_authorization_events where user_role_membership_id = v_m) = 2,
    'the membership has request and approval events');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_m, 'reject', 'already decided')), '55000', 'a decided request cannot be re-decided');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.set_my_role_preference(''rider'')'), 'a held role can be selected');

  -- Suspend, reinstate, revoke.
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_restrict_role_membership(%L, %L, %L)', v_m, 'suspend', 'self suspension')), '42501',
    'a user cannot restrict memberships');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_restrict_role_membership(%L, %L, %L)', v_m, 'suspend', 'compliance review')), 'suspend');
  perform pg_temp.assert(not pg_temp.hr('x', 'rider'), 'a suspended membership grants nothing');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_restrict_role_membership(%L, %L, %L)', v_m, 'reinstate', 'review cleared')), 'reinstate');
  perform pg_temp.assert(pg_temp.hr('x', 'rider'), 'a reinstated membership works again');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_restrict_role_membership(%L, %L, %L)', v_m, 'revoke', 'documents withdrawn')), 'revoke');
  perform pg_temp.assert(not pg_temp.hr('x', 'rider'), 'a revoked membership grants nothing');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_restrict_role_membership(%L, %L, %L)', v_m, 'reinstate', 'trying to undo a revocation')), '55000',
    'a revoked membership cannot be reinstated');
  perform pg_temp.assert_fails(format('update core.user_role_memberships set status = %L, status_changed_at = now(), status_changed_by = %L where id = %L', 'approved', pg_temp.u('a'), v_m),
    '23001', null, '%not permitted%', 'the database refuses a revoked-to-approved transition');
  perform pg_temp.assert_fails(format('update core.user_role_memberships set role_id = (select id from core.roles where code = %L) where id = %L', 'motorcycle_owner', v_m),
    '23001', null, null, 'a membership role cannot be rewritten');
  -- After revocation a fresh request is allowed and history keeps the old row.
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.request_role_membership(''rider'')'), 'a new request after revocation');
  perform pg_temp.assert((select count(*) from core.user_role_memberships m join core.roles r on r.id = m.role_id where m.profile_id = pg_temp.u('x') and r.code = 'rider') = 2,
    'revoked memberships are kept as history');

  -- Rejection and a second role.
  v_res := pg_temp.call_as(pg_temp.u('y'), 'authenticated', 'public.request_role_membership(''motorcycle_owner'')');
  v_m2 := v_res::uuid;
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_m2, 'reject', 'ownership not evidenced')), 'reject');
  perform pg_temp.assert(not pg_temp.hr('y', 'motorcycle_owner'), 'a rejected membership grants nothing');
  perform pg_temp.assert_fails(format('update core.user_role_memberships set status = %L, status_changed_at = now(), status_changed_by = %L where id = %L', 'approved', pg_temp.u('a'), v_m2),
    '23001', null, null, 'a rejected membership cannot be approved');

  -- Expiry.
  v_res := pg_temp.call_as(pg_temp.u('y'), 'authenticated', 'public.request_role_membership(''motorcycle_owner'')');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', v_res::uuid, 'approve', 'ownership evidenced offline')), 'approve owner');
  perform pg_temp.assert(pg_temp.hr('y', 'motorcycle_owner'), 'Owner membership active');
  update core.user_role_memberships set valid_from = now() - interval '2 hours', valid_until = now() - interval '1 hour' where id = v_res::uuid;
  perform pg_temp.assert(not pg_temp.hr('y', 'motorcycle_owner'), 'an expired membership grants nothing');
  perform pg_temp.check_result('m002_role_lifecycle', 'PASS');
end
$lifecycle$;

-- 9. Server-enforced phone verification for customer-facing role requests.
do $verified_phone_requests$
declare
  v_res text;
  v_rider_request uuid;
  v_owner_request uuid;
  v_membership uuid;
  v_audit_cursor bigint;
  v_audit_count bigint;
  v_outbox_count bigint;
  v_fn record;
  v_role text;
begin
  perform pg_temp.mk_user('phone_rider', 'phone.rider@m002.test', '+2348010000101', true, true);
  perform pg_temp.mk_user('phone_owner', 'phone.owner@m002.test', '+2348010000102', true, true);
  perform pg_temp.mk_user('phone_unverified', 'phone.unverified@m002.test', '+2348010000103', true, false);
  perform pg_temp.mk_user('phone_missing', 'phone.missing@m002.test', null, true, false);
  perform pg_temp.mk_user('phone_blank', 'phone.blank@m002.test', '', true, false);
  perform pg_temp.mk_user('phone_email_only', 'phone.email-only@m002.test', null, true, false);
  perform pg_temp.mk_user('phone_metadata', 'phone.metadata@m002.test', '+2348010000104', true, false);
  perform pg_temp.mk_user('phone_inactive', 'phone.inactive@m002.test', '+2348010000105', true, true);
  perform pg_temp.mk_user('phone_duplicate', 'phone.duplicate@m002.test', '+2348010000106', true, true);
  perform pg_temp.mk_user('phone_approved', 'phone.approved@m002.test', '+2348010000107', true, true);
  perform pg_temp.mk_user('phone_history', 'phone.history@m002.test', '+2348010000108', true, true);
  perform pg_temp.mk_user('phone_revoke', 'phone.revoke@m002.test', '+2348010000109', true, true);
  perform pg_temp.mk_user('phone_audit_failure', 'phone.audit-failure@m002.test', '+2348010000110', true, true);

  update auth.users
     set raw_user_meta_data = jsonb_build_object('phone_verified', true)
   where id = pg_temp.u('phone_metadata');
  insert into core.roles (code, kind, display_name)
  values ('merchant', 'customer_facing', 'Merchant');

  select p.prosecdef, pg_catalog.pg_get_userbyid(p.proowner) as function_owner, p.proconfig
    into v_fn
    from pg_catalog.pg_proc p
   where p.oid = 'public.request_role_membership(text)'::regprocedure;
  perform pg_temp.assert(v_fn.function_owner = current_user, 'the request function keeps the migration-owner owner');
  perform pg_temp.assert(v_fn.prosecdef, 'the request function remains SECURITY DEFINER');
  perform pg_temp.assert(
    exists (select 1 from unnest(coalesce(v_fn.proconfig, '{}'::text[])) c where c ~ '^search_path=(""|'''')?$'),
    'the request function keeps an empty search_path');
  perform pg_temp.assert(has_function_privilege('authenticated', 'public.request_role_membership(text)', 'EXECUTE'),
    'authenticated can execute the request function');
  perform pg_temp.assert(not exists (
    select 1
      from pg_catalog.pg_proc p,
           lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     where p.oid = 'public.request_role_membership(text)'::regprocedure
       and a.grantee = 0 and a.privilege_type = 'EXECUTE'),
    'PUBLIC has no request-function EXECUTE privilege');
  foreach v_role in array pg_temp.roles7() loop
    if v_role <> 'authenticated' then
      perform pg_temp.assert(not has_function_privilege(v_role, 'public.request_role_membership(text)', 'EXECUTE'),
        v_role || ' cannot execute the request function');
    end if;
    perform pg_temp.assert(not has_table_privilege(v_role, 'auth.users', 'SELECT')
                           and not has_column_privilege(v_role, 'auth.users', 'id', 'SELECT')
                           and not has_column_privilege(v_role, 'auth.users', 'phone', 'SELECT')
                           and not has_column_privilege(v_role, 'auth.users', 'phone_confirmed_at', 'SELECT'),
      v_role || ' cannot read Auth phone data');
  end loop;
  perform pg_temp.assert(has_column_privilege(current_user, 'auth.users', 'id', 'SELECT')
                         and has_column_privilege(current_user, 'auth.users', 'phone', 'SELECT')
                         and has_column_privilege(current_user, 'auth.users', 'phone_confirmed_at', 'SELECT'),
    'the function owner can read the required Auth identity and verification columns');
  perform pg_temp.assert(to_regclass('auth.users') is not null
                         and exists (select 1 from pg_catalog.pg_attribute
                                      where attrelid = 'auth.users'::regclass and attname = 'id' and not attisdropped)
                         and exists (select 1 from pg_catalog.pg_attribute
                                      where attrelid = 'auth.users'::regclass and attname = 'phone' and not attisdropped)
                         and exists (select 1 from pg_catalog.pg_attribute
                                      where attrelid = 'auth.users'::regclass and attname = 'phone_confirmed_at' and not attisdropped),
    'the expected Supabase Auth phone columns exist');
  perform pg_temp.assert((select pg_catalog.format_type(p.prorettype, null) = 'uuid'
                            from pg_catalog.pg_proc p
                           where p.oid = 'public.request_role_membership(text)'::regprocedure),
    'the request function still returns only the membership identifier');
  perform pg_temp.assert(not exists (
    select 1
      from pg_catalog.pg_class c,
           lateral aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
     where c.oid = 'auth.users'::regclass
       and a.grantee = 0 and a.privilege_type = 'SELECT'),
    'PUBLIC has no direct Auth user read privilege');

  v_res := pg_temp.call_as(pg_temp.u('phone_rider'), 'authenticated',
    'public.request_role_membership(''rider'')');
  perform pg_temp.expect_ok(v_res, 'a verified phone can request Rider membership');
  v_rider_request := v_res::uuid;
  v_res := pg_temp.call_as(pg_temp.u('phone_owner'), 'authenticated',
    'public.request_role_membership(''motorcycle_owner'')');
  perform pg_temp.expect_ok(v_res, 'a verified phone can request Motorcycle Owner membership');
  v_owner_request := v_res::uuid;

  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_unverified'), 'authenticated',
    'public.request_role_membership(''rider'')'), 'PZ001', 'an unverified phone is rejected');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_missing'), 'authenticated',
    'public.request_role_membership(''rider'')'), 'PZ001', 'a missing phone is rejected');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_blank'), 'authenticated',
    'public.request_role_membership(''rider'')'), 'PZ001', 'a blank phone is rejected');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_email_only'), 'authenticated',
    'public.request_role_membership(''motorcycle_owner'')'), 'PZ001',
    'confirmed email alone does not satisfy phone verification');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_metadata'), 'authenticated',
    'public.request_role_membership(''rider'')'), 'PZ001',
    'user metadata cannot imitate phone verification');
  perform pg_temp.expect(pg_temp.call_as(null, 'authenticated',
    'public.request_role_membership(''rider'')'), '28000', 'a missing authenticated identity is rejected');

  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated',
    format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('phone_inactive'), 'suspended', 'test inactive request')),
    'the inactive-account fixture is suspended');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_inactive'), 'authenticated',
    'public.request_role_membership(''rider'')'), '42501', 'an inactive profile cannot request membership');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_rider'), 'authenticated',
    'public.request_role_membership(''merchant'')'), '22023',
    'unsupported customer-facing roles cannot be requested');

  v_res := pg_temp.call_as(pg_temp.u('phone_duplicate'), 'authenticated',
    'public.request_role_membership(''rider'')');
  perform pg_temp.expect_ok(v_res, 'the first pending Rider request succeeds');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_duplicate'), 'authenticated',
    'public.request_role_membership(''rider'')'), '23505', 'a duplicate pending request is rejected');
  perform pg_temp.assert((select count(*) from core.user_role_memberships m
                           join core.roles r on r.id = m.role_id
                          where m.profile_id = pg_temp.u('phone_duplicate') and r.code = 'rider') = 1,
    'a duplicate call creates no second pending row');

  v_res := pg_temp.call_as(pg_temp.u('phone_approved'), 'authenticated',
    'public.request_role_membership(''motorcycle_owner'')');
  perform pg_temp.expect_ok(v_res, 'the initial Owner request succeeds');
  v_membership := v_res::uuid;
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated',
    format('public.staff_decide_role_membership(%L, %L, %L)', v_membership, 'approve', 'test approval')),
    'the Owner request is approved by staff');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('phone_approved'), 'authenticated',
    'public.request_role_membership(''motorcycle_owner'')'), '23505',
    'an existing approved membership cannot create another request');
  perform pg_temp.assert(pg_temp.hr('phone_approved', 'motorcycle_owner')
                         and (select count(*) from core.user_role_memberships
                               where profile_id = pg_temp.u('phone_approved') and role_id =
                                 (select id from core.roles where code = 'motorcycle_owner')) = 1,
    'the approved membership remains the sole live row');

  v_res := pg_temp.call_as(pg_temp.u('phone_history'), 'authenticated',
    'public.request_role_membership(''rider'')');
  v_membership := v_res::uuid;
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated',
    format('public.staff_decide_role_membership(%L, %L, %L)', v_membership, 'reject', 'test rejection')),
    'the request is rejected');
  perform pg_temp.assert(not pg_temp.hr('phone_history', 'rider')
                         and exists (select 1 from core.user_role_memberships
                                      where id = v_membership and status = 'rejected'),
    'rejected history remains and grants no access');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('phone_history'), 'authenticated',
    'public.request_role_membership(''rider'')'), 'a fresh request after rejection remains possible');
  perform pg_temp.assert((select count(*) from core.user_role_memberships m
                           join core.roles r on r.id = m.role_id
                          where m.profile_id = pg_temp.u('phone_history') and r.code = 'rider') = 2,
    'the rejected row remains alongside the new request');

  v_res := pg_temp.call_as(pg_temp.u('phone_revoke'), 'authenticated',
    'public.request_role_membership(''motorcycle_owner'')');
  v_membership := v_res::uuid;
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated',
    format('public.staff_decide_role_membership(%L, %L, %L)', v_membership, 'approve', 'test approval')),
    'the request is approved before revocation');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated',
    format('public.staff_restrict_role_membership(%L, %L, %L)', v_membership, 'revoke', 'test revocation')),
    'the approved membership is revoked');
  perform pg_temp.assert(not pg_temp.hr('phone_revoke', 'motorcycle_owner')
                         and exists (select 1 from core.user_role_memberships where id = v_membership and status = 'revoked'),
    'revoked history remains and grants no access');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('phone_revoke'), 'authenticated',
    'public.request_role_membership(''motorcycle_owner'')'), 'a fresh request after revocation remains possible');
  perform pg_temp.assert((select count(*) from core.user_role_memberships m
                           join core.roles r on r.id = m.role_id
                          where m.profile_id = pg_temp.u('phone_revoke') and r.code = 'motorcycle_owner') = 2,
    'the revoked row remains alongside the new request');

  perform pg_temp.assert(exists (select 1 from core.membership_authorization_events
                                  where user_role_membership_id = v_rider_request
                                    and event_type = 'requested' and actor_id = pg_temp.u('phone_rider')
                                    and actor_kind = 'user'),
    'a successful request writes an accurately attributed membership event');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs
                                  where action = 'role_membership.requested'
                                    and resource_id = v_rider_request
                                    and actor_id = pg_temp.u('phone_rider')
                                    and actor_kind = 'user'
                                    and after_state = jsonb_build_object('role', 'rider', 'status', 'pending')),
    'a successful request writes a minimal, accurate audit record');
  perform pg_temp.assert(not exists (select 1 from audit.audit_logs
                                      where resource_id in (v_rider_request, v_owner_request)
                                        and coalesce(before_state::text, '') || coalesce(after_state::text, '') || coalesce(reason, '')
                                            like any (array['%phone.rider@m002.test%', '%+2348010000101%',
                                                           '%phone.owner@m002.test%', '%+2348010000102%'])),
    'request audit records contain no phone or email values');

  select last_seq into v_audit_cursor from audit.stream_cursors where stream = 'security';
  select count(*) into v_audit_count from audit.audit_logs;
  select count(*) into v_outbox_count from audit.audit_export_outbox;
  create function private.m002_fail_role_request_audit() returns trigger
    language plpgsql set search_path = '' as $fail$
  begin
    raise exception 'simulated request audit failure' using errcode = 'P0001';
  end;
  $fail$;
  create trigger m002_fail_role_request_audit
    before insert on audit.audit_logs
    for each row
    when (new.action = 'role_membership.requested')
    execute function private.m002_fail_role_request_audit();
  v_res := pg_temp.call_as(pg_temp.u('phone_audit_failure'), 'authenticated',
    'public.request_role_membership(''rider'')');
  perform pg_temp.expect(v_res, 'P0001', 'a failed request audit aborts the membership request');
  drop trigger m002_fail_role_request_audit on audit.audit_logs;
  drop function private.m002_fail_role_request_audit();
  perform pg_temp.assert(not exists (select 1 from core.user_role_memberships m
                                      join core.roles r on r.id = m.role_id
                                     where m.profile_id = pg_temp.u('phone_audit_failure') and r.code = 'rider')
                         and not exists (select 1 from core.membership_authorization_events e
                                          join core.user_role_memberships m on m.id = e.user_role_membership_id
                                          join core.roles r on r.id = m.role_id
                                         where m.profile_id = pg_temp.u('phone_audit_failure') and r.code = 'rider'),
    'membership and event writes roll back when request audit fails');
  perform pg_temp.assert((select last_seq from audit.stream_cursors where stream = 'security') = v_audit_cursor,
    'the audit cursor rolls back when request audit fails');
  perform pg_temp.assert((select count(*) from audit.audit_logs) = v_audit_count
                         and (select count(*) from audit.audit_export_outbox) = v_outbox_count,
    'audit log and export outbox writes roll back when request audit fails');
  perform pg_temp.check_result('m002_verified_phone_role_requests', 'PASS');
end
$verified_phone_requests$;

-- 10. Account status.
do $status$
declare
  v_x text := 'x';
begin
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('y'), 'suspended', 'not authorised')), '42501', 'ordinary users cannot suspend accounts');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('a'), 'suspended', 'suspending myself')), '42501', 'staff cannot change their own status');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('x'), 'deleted', 'invalid status value')), '22023', 'only approved status values exist');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('x'), 'suspended', 'fraud investigation')), 'suspend an account');
  perform pg_temp.assert(not pg_temp.hr('x', 'customer'), 'a suspended account holds no role');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.update_my_profile(''Blocked'', null, null, null)'), '42501', 'a suspended account cannot change its profile');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.request_role_membership(''motorcycle_owner'')'), '42501', 'a suspended account cannot request roles');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.get_my_profile()'), 'a suspended user can still see their own status');
  perform pg_temp.assert((pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'public.get_my_access()')::jsonb -> 'customer_facing_roles') = '[]'::jsonb,
    'a suspended account reports no active roles');
  perform pg_temp.assert(exists (select 1 from core.account_status_events where profile_id = pg_temp.u('x') and previous_status = 'active' and new_status = 'suspended' and actor_id = pg_temp.u('a') and actor_kind = 'staff'),
    'the suspension has an event with the staff actor');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'account.status_changed' and resource_id = pg_temp.u('x') and reason = 'fraud investigation'),
    'the suspension is audited with its reason');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('x'), 'suspended', 'already suspended')), '55000', 'a no-op status change is refused');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('x'), 'active', 'investigation closed')), 'reinstate an account');
  perform pg_temp.assert(pg_temp.hr('x', 'customer'), 'a reinstated account holds its roles again');
  perform pg_temp.assert_fails(format('update core.account_status_events set reason = %L', 'rewritten'), '23001', null, null, 'status events are append-only');
  -- A suspended staff account loses all staff authority immediately.
  update core.profiles set account_status = 'suspended' where id = pg_temp.u('a');
  perform pg_temp.assert(not pg_temp.hs('a', 'staff.membership.grant'), 'a suspended administrator holds no permission');
  update core.profiles set account_status = 'active' where id = pg_temp.u('a');
  perform pg_temp.assert(pg_temp.hs('a', 'staff.membership.grant'), 'authority returns with the active status');
  perform pg_temp.check_result('m002_account_status', 'PASS');
end
$status$;

-- 11. Internal staff authorization.
do $staff$
declare
  v_res text;
  v_ops uuid;
  v_adm uuid;
  v_bootstrap uuid := (select id from core.admin_bootstrap_records);
  v_catalog_perm uuid := (select id from core.permissions where code = 'profile.read_sensitive');
  r text;
begin
  perform pg_temp.mk_user('s1', 's1@m002.test', '+2348010000011', true, true);
  perform pg_temp.mk_user('s2', 's2@m002.test', '+2348010000012', true, true);
  perform pg_temp.mk_user('s3', 's3@m002.test', '+2348010000013', true, true);
  perform pg_temp.mk_user('c', 'c@m002.test', '+2348010000014', true, true);

  -- Non-staff and scope fail-closed.
  perform pg_temp.assert(not pg_temp.hs('x', 'staff.membership.grant'), 'a customer holds no staff permission');
  perform pg_temp.assert(not private.has_staff_permission(pg_temp.u('a'), 'staff.membership.grant', 'organization', gen_random_uuid()), 'a non-platform scope is denied');
  perform pg_temp.assert(not private.has_staff_permission(pg_temp.u('a'), 'staff.membership.grant', 'platform', gen_random_uuid()), 'a platform scope with a reference is denied');
  perform pg_temp.assert(not private.has_staff_permission(pg_temp.u('a'), 'no.such.permission'), 'an unknown permission is denied');
  perform pg_temp.assert(not private.has_staff_permission(null, 'staff.membership.grant'), 'a null profile is denied');
  perform pg_temp.assert_fails(format('insert into core.internal_staff_memberships (profile_id, role_id, status, scope_type, scope_ref, approved_at, granted_by, reason) values (%L, (select id from core.roles where code = %L), %L, %L, %L, now(), %L, %L)',
    pg_temp.u('s1'), 'operations', 'active', 'organization', gen_random_uuid(), pg_temp.u('a'), 'scope test'), '23514', 'internal_staff_memberships_scope_valid', null,
    'only the platform scope can be stored');

  -- Agent profiles never authorise; Agent memberships are unavailable.
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s1'), 'agent', 'agent onboarding')), '0A000', 'an Agent staff membership cannot be granted yet');
  perform pg_temp.assert_fails(format('insert into core.internal_staff_memberships (profile_id, role_id, status, approved_at, granted_by, reason) values (%L, (select id from core.roles where code = %L), %L, now(), %L, %L)',
    pg_temp.u('s1'), 'agent', 'active', pg_temp.u('a'), 'direct insert'), '0A000', null, null, 'the database refuses an Agent membership');

  -- Self-grant and unauthorised grants.
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('a'), 'operations', 'granting myself')), '42501', 'an administrator cannot grant themselves');
  perform pg_temp.assert_fails(format('insert into core.internal_staff_memberships (profile_id, role_id, status, approved_at, granted_by, reason) values (%L, (select id from core.roles where code = %L), %L, now(), %L, %L)',
    pg_temp.u('s1'), 'operations', 'active', pg_temp.u('s1'), 'direct self grant'), '23514', 'internal_staff_memberships_no_self_grant', null, 'the database refuses self-grant');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s1'), 'operations', 'customer attempt')), '42501', 'a customer cannot grant staff roles');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s1'), 'customer', 'wrong role kind')), '22023', 'a customer-facing role is not a staff role');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s1'), 'operations', 'x')), '22023', 'a reason is mandatory');

  -- Operations: active, but holds no permission.
  v_res := pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s1'), 'operations', 'operations onboarding'));
  perform pg_temp.expect_ok(v_res, 'grant operations');
  v_ops := v_res::uuid;
  perform pg_temp.assert((select status = 'active' and granted_by = pg_temp.u('a') from core.internal_staff_memberships where id = v_ops), 'the operations membership is active with a recorded grantor');
  perform pg_temp.assert(not exists (select 1 from core.permissions p where pg_temp.hs('s1', p.code)), 'an operations member holds no permission');
  perform pg_temp.assert((pg_temp.call_as(pg_temp.u('s1'), 'authenticated', 'public.get_my_access()')::jsonb -> 'staff_roles') = '["operations"]'::jsonb, 'get_my_access reports the staff role');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s2'), 'operations', 'escalation attempt')), '42501', 'operations cannot grant');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_get_profile(%L, %L)', pg_temp.u('x'), 'operations curiosity')), '42501', 'operations cannot read sensitive profiles');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_decide_role_membership(%L, %L, %L)', gen_random_uuid(), 'approve', 'operations attempt')), '42501', 'operations cannot decide memberships');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_revoke_membership(%L, %L)', v_ops, 'revoking own role')), '42501', 'operations cannot revoke');

  -- Administrator grants need a second approver.
  v_res := pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s2'), 'administrator', 'second administrator request'));
  perform pg_temp.expect_ok(v_res, 'request a second administrator');
  v_adm := v_res::uuid;
  perform pg_temp.assert((select status = 'pending_approval' from core.internal_staff_memberships where id = v_adm), 'an administrator grant waits for a second approver');
  perform pg_temp.assert(not pg_temp.hs('s2', 'staff.membership.grant'), 'a pending_approval membership grants nothing');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_approve_membership(%L, %L)', v_adm, 'approving my own grant')), '42501', 'the grantor cannot second-approve');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s2'), 'authenticated', format('public.staff_approve_membership(%L, %L)', v_adm, 'approving myself')), '42501', 'the grantee cannot approve themselves');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_approve_membership(%L, %L)', v_adm, 'operations approving')), '42501', 'an approver must hold the grant permission');
  perform pg_temp.assert_fails(format('update core.internal_staff_memberships set status = %L, approved_at = now() where id = %L', 'active', v_adm), '23514', null, '%second approver%',
    'the database refuses to activate an administrator without a second approver');
  perform pg_temp.assert_fails(format('update core.internal_staff_memberships set status = %L, approved_at = now(), second_approver = %L where id = %L', 'active', pg_temp.u('a'), v_adm), '23514', 'internal_staff_memberships_approver_distinct', null,
    'the database refuses the grantor as second approver');
  perform pg_temp.assert_fails(format('update core.internal_staff_memberships set role_id = (select id from core.roles where code = %L) where id = %L', 'operations', v_adm), '23001', null, null,
    'a membership role cannot be rewritten after the fact');

  -- A second valid administrator (fixture only: carries a bootstrap link so the owner can seed it) approves.
  insert into core.internal_staff_memberships (profile_id, role_id, status, approved_at, bootstrap_record_id, reason)
  values (pg_temp.u('c'), (select id from core.roles where code = 'administrator'), 'active', now(), v_bootstrap, 'test fixture second administrator');
  perform pg_temp.assert(pg_temp.hs('c', 'staff.membership.grant'), 'fixture administrator is valid');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('c'), 'authenticated', format('public.staff_approve_membership(%L, %L)', v_adm, 'independent second approval')), 'a distinct authorised approver can approve');
  perform pg_temp.assert(pg_temp.hs('s2', 'staff.membership.grant') and exists (select 1 from core.internal_staff_memberships where id = v_adm and second_approver = pg_temp.u('c') and granted_by = pg_temp.u('a')),
    'the approved administrator holds permissions and both approvers are recorded');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'staff_membership.second_approved' and actor_id = pg_temp.u('c')), 'second approval is audited');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('c'), 'authenticated', format('public.staff_approve_membership(%L, %L)', v_adm, 'repeat approval')), '55000', 'an active membership cannot be approved again');

  -- Delegation: only delegable permissions the grantor holds can be passed on.
  insert into core.role_permissions (role_id, permission_id, valid_from)
  values ((select id from core.roles where code = 'operations'), v_catalog_perm, now() - interval '2 hours');
  perform pg_temp.assert(pg_temp.hs('s1', 'profile.read_sensitive'), 'a current role-permission mapping takes effect immediately');
  v_res := pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_get_profile(%L, %L)', pg_temp.u('y'), 'support ticket 1234'));
  perform pg_temp.expect_ok(v_res, 'permitted sensitive read');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where action = 'profile.sensitive_read' and actor_id = pg_temp.u('s1') and resource_id = pg_temp.u('y') and reason = 'support ticket 1234'),
    'the sensitive read is audited with actor, subject and reason');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_get_profile(%L, %L)', pg_temp.u('y'), 'x')), '22023', 'the sensitive read needs a reason');
  update core.permissions set is_delegable = false where code = 'profile.read_sensitive';
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_grant_membership(%L, %L, %L)', pg_temp.u('s3'), 'operations', 'delegation test')), '42501',
    'a role containing a non-delegable permission cannot be granted');
  update core.permissions set is_delegable = true where code = 'profile.read_sensitive';
  update core.role_permissions set valid_until = now() - interval '1 hour'
   where role_id = (select id from core.roles where code = 'operations') and permission_id = v_catalog_perm;
  perform pg_temp.assert(not pg_temp.hs('s1', 'profile.read_sensitive'), 'an expired role-permission mapping grants nothing');
  perform pg_temp.assert_fails('delete from core.role_permissions', '23001', null, null, 'role-permission mappings cannot be deleted');
  perform pg_temp.assert_fails(format('update core.role_permissions set valid_until = now() where role_id = (select id from core.roles where code = %L)', 'operations'), '23001', null, null,
    'an end date cannot be changed once set');

  -- Contact safeguards: an administrator without a verified contact holds no authority.
  update auth.users set phone_confirmed_at = null, email_confirmed_at = null where id = pg_temp.u('c');
  perform pg_temp.assert(not pg_temp.hs('c', 'staff.membership.grant'), 'losing every verified contact suspends staff authority');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('c'), 'authenticated', format('public.staff_get_profile(%L, %L)', pg_temp.u('x'), 'contact safeguard check')), '42501', 'an unverified administrator is refused');
  update auth.users set phone_confirmed_at = now() where id = pg_temp.u('c');
  perform pg_temp.assert(pg_temp.hs('c', 'staff.membership.grant'), 'verification restores authority');
  update auth.users set phone_confirmed_at = now(), email_confirmed_at = now() where id = pg_temp.u('c');

  -- Revocation and the last-administrator guard.
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('s1'), 'authenticated', format('public.staff_revoke_membership(%L, %L)', v_adm, 'operations attempt')), '42501', 'only holders of the revoke permission can revoke');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('c'), 'authenticated', format('public.staff_revoke_membership(%L, %L)', v_adm, 'second administrator no longer required')), 'revoke an administrator');
  perform pg_temp.assert(not pg_temp.hs('s2', 'staff.membership.grant'), 'a revoked membership grants nothing');
  perform pg_temp.assert_fails(format('update core.internal_staff_memberships set status = %L, revoked_at = null, revoked_by = null where id = %L', 'active', v_adm), '23001', null, null,
    'a revoked staff membership cannot be reactivated');
  perform pg_temp.expect_ok(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_revoke_membership(%L, %L)', (select id from core.internal_staff_memberships where profile_id = pg_temp.u('c') and status = 'active'), 'fixture administrator removed')), 'revoke the fixture administrator');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_revoke_membership(%L, %L)', pg_temp.u('a_membership'), 'revoking the last administrator')), '55000',
    'the last valid administrator cannot be revoked');
  perform pg_temp.assert(pg_temp.hs('a', 'staff.membership.grant'), 'the last administrator keeps authority');
  perform pg_temp.check_result('m002_staff_authorization', 'PASS');
end
$staff$;

-- 12. Audit integrity.
do $audit$
declare
  v_before bigint;
  v_status text;
  v_res text;
  v_cursor bigint;
begin
  perform pg_temp.assert_fails('update audit.audit_logs set reason = reason', '23001', null, null, 'audit rows cannot be updated');
  perform pg_temp.assert_fails('delete from audit.audit_logs', '23001', null, null, 'audit rows cannot be deleted');
  perform pg_temp.assert(exists (select 1 from pg_trigger where tgrelid = 'audit.audit_logs'::regclass
                               and tgname = 'audit_logs_reject_truncate' and not tgisinternal
                               and (tgtype & 32) = 32 and tgenabled <> 'D'),
    'the audit log has an enabled BEFORE TRUNCATE immutability trigger');
  -- PostgreSQL rejects truncating a referenced table by itself before firing triggers (0A000).
  -- Include the referencing export queue in the same TRUNCATE so the immutability trigger is exercised.
  perform pg_temp.assert_fails('truncate audit.audit_logs, audit.audit_export_outbox', '23001', null, null,
    'audit rows and their export queue cannot be truncated');
  perform pg_temp.assert_fails('truncate audit.audit_export_outbox', '23001', null, null, 'the export queue cannot be truncated');
  perform pg_temp.assert_fails('delete from audit.stream_cursors', '23001', null, null, 'the cursor cannot be deleted');
  perform pg_temp.assert_fails('update core.membership_authorization_events set reason = reason', '23001', null, null, 'membership events are append-only');
  perform pg_temp.assert_fails('truncate core.profiles cascade', '23001', null, null, 'profiles cannot be truncated');
  perform pg_temp.assert((select count(*) = max(stream_seq) - min(stream_seq) + 1 from audit.audit_logs where stream = 'security'), 'audit sequence numbers are contiguous');
  perform pg_temp.assert((select last_seq = max(stream_seq) from audit.stream_cursors c join audit.audit_logs l on l.stream = c.stream where c.stream = 'security' group by c.last_seq),
    'the cursor equals the highest audit sequence');
  perform pg_temp.assert(not exists (select 1 from audit.audit_logs l where not exists (select 1 from audit.audit_export_outbox o where o.audit_log_id = l.id)),
    'every audit row has an export queue row');
  perform pg_temp.assert((select count(*) from audit.audit_export_outbox) = (select count(*) from audit.audit_logs), 'one export row per audit row');
  select last_seq into v_cursor from audit.stream_cursors where stream = 'security';
  perform pg_temp.assert_fails('update audit.stream_cursors set last_seq = last_seq + 2', '23001', null, null, 'the cursor cannot skip numbers');
  perform pg_temp.assert_fails('update audit.stream_cursors set last_seq = last_seq - 1', '23001', null, null, 'the cursor cannot go backwards');
  perform pg_temp.assert_fails('update audit.audit_export_outbox set status = status', '23001', null, null, 'export rows only move from pending to acknowledged');
  perform pg_temp.assert_fails('update audit.audit_export_outbox set audit_log_id = gen_random_uuid()', '23001', null, null, 'export rows cannot be repointed');
  perform pg_temp.assert(not exists (select 1 from audit.audit_logs
                                      where coalesce(before_state::text, '') || coalesce(after_state::text, '') || coalesce(reason, '') like any (array['%@m002.test%', '%+234%'])),
    'audit rows hold no contact values');
  perform pg_temp.assert(not exists (select 1 from audit.audit_logs where actor_kind = 'staff' and actor_id is null), 'staff audit rows always identify the actor');
  perform pg_temp.assert(exists (select 1 from audit.audit_logs where actor_kind = 'user' and actor_id = pg_temp.u('x')), 'user actions are attributed to the user');

  -- A failing audit write rolls back the audited change (no unaudited sensitive change).
  create function private.m002_fail_audit() returns trigger language plpgsql set search_path = '' as $f$
  begin
    raise exception 'simulated audit failure' using errcode = 'P0001';
  end;
  $f$;
  create trigger m002_fail_audit before insert on audit.audit_logs for each row execute function private.m002_fail_audit();
  v_res := pg_temp.call_as(pg_temp.u('a'), 'authenticated', format('public.staff_set_account_status(%L, %L, %L)', pg_temp.u('y'), 'suspended', 'audit failure test'));
  perform pg_temp.expect(v_res, 'P0001', 'the domain change fails when its audit row cannot be written');
  drop trigger m002_fail_audit on audit.audit_logs;
  drop function private.m002_fail_audit();
  select account_status into v_status from core.profiles where id = pg_temp.u('y');
  perform pg_temp.assert(v_status = 'active', 'the account status is unchanged after an audit failure');
  perform pg_temp.assert(not exists (select 1 from core.account_status_events where profile_id = pg_temp.u('y') and new_status = 'suspended'), 'no status event survives an audit failure');
  perform pg_temp.assert((select last_seq from audit.stream_cursors where stream = 'security') = v_cursor, 'the cursor is not advanced by a failed audited operation');
  perform pg_temp.check_result('m002_audit_integrity', 'PASS');
end
$audit$;

-- 13. Auth user deletion.
do $deletion$
begin
  perform pg_temp.assert_fails(format('delete from auth.users where id = %L', pg_temp.u('x')), '23503', 'profiles_auth_user_fkey', null,
    'an Auth user with a profile cannot be hard-deleted');
  perform pg_temp.assert(exists (select 1 from core.profiles where id = pg_temp.u('x')) and exists (select 1 from auth.users where id = pg_temp.u('x')),
    'the profile and Auth user remain after a refused deletion');
  perform pg_temp.assert(exists (select 1 from core.profile_contact_points where profile_id = pg_temp.u('x')) ,
    'fixture profile has contact points');
  perform pg_temp.mk_user('anon2', null, null, false, false, true);
  delete from auth.users where id = pg_temp.u('anon2');
  perform pg_temp.assert(not exists (select 1 from auth.users where id = pg_temp.u('anon2')), 'an anonymous Auth user without a profile can be deleted');
  perform pg_temp.assert_fails(format('delete from core.profiles where id = %L', pg_temp.u('x')), '23001', null, null, 'a profile cannot be deleted directly');
  perform pg_temp.check_result('m002_auth_deletion', 'PASS');
end
$deletion$;

-- 14. Reference reads.
do $reference$
begin
  perform pg_temp.assert((pg_temp.call_as(pg_temp.u('x'), 'authenticated', '(select count(*) from public.get_reference_delivery_statuses())')::bigint)
                         = (select count(*) from dispatch.delivery_status_catalog) and (select count(*) from dispatch.delivery_status_catalog) > 0,
    'authenticated reads the delivery status reference through the narrow function');
  perform pg_temp.assert((pg_temp.call_as(pg_temp.u('x'), 'authenticated', '(select count(*) from public.get_reference_currencies() where code = ''NGN'')')::bigint) = 1,
    'authenticated reads transactable currencies through the narrow function');
  perform pg_temp.assert((pg_temp.call_as(pg_temp.u('x'), 'authenticated', '(select count(*) from public.get_reference_currencies())')::bigint)
                         = (select count(*) from finance.currencies where is_transactable), 'only transactable currencies are exposed');
  perform pg_temp.expect(pg_temp.call_as(null, 'anon', '(select count(*) from public.get_reference_delivery_statuses())'), '42501', 'anon cannot read reference data');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'service_role', '(select count(*) from public.get_reference_currencies())'), '42501', 'service_role has no function grant');
  perform pg_temp.expect(pg_temp.call_as(pg_temp.u('x'), 'authenticated', 'select count(*) from finance.currencies', true), '42501', 'reference tables stay closed to direct reads');
  perform pg_temp.check_result('m002_reference_access', 'PASS');
end
$reference$;

-- 15. Default privileges: new objects in core and audit grant nothing to any non-owner role.
do $defaults$
declare
  s text;
  r text;
begin
  foreach s in array array['core', 'audit'] loop
    execute format('create table %I.m002_probe (id int)', s);
    execute format('create sequence %I.m002_probe_seq', s);
    foreach r in array pg_temp.roles7() loop
      perform pg_temp.assert(not has_table_privilege(r, s || '.m002_probe', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'),
        'new table in ' || s || ' grants nothing to ' || r);
      perform pg_temp.assert(not has_sequence_privilege(r, s || '.m002_probe_seq', 'USAGE,SELECT,UPDATE'),
        'new sequence in ' || s || ' grants nothing to ' || r);
    end loop;
    execute format('drop table %I.m002_probe', s);
    execute format('drop sequence %I.m002_probe_seq', s);
  end loop;
  perform pg_temp.assert(not exists (select 1 from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace where n.nspname in ('core', 'audit', 'private')),
    'no default privileges are configured for core, audit or private');
  perform pg_temp.check_result('m002_default_privileges', 'PASS');
end
$defaults$;

-- 16. RLS and role isolation on every M002 table, for every client and worker role.
insert into audit.retention_classes (code, description) values ('m002_probe', 'fixture row for RLS verification');

do $rls_a$
declare
  r text;
  t text;
  c text;
begin
  -- Phase A: with no grants, every role is denied every operation.
  foreach r in array pg_temp.roles7() loop
    foreach t in array pg_temp.m002_tables() loop
      select a.attname into c from pg_attribute a where a.attrelid = t::regclass and a.attnum > 0 and not a.attisdropped order by a.attnum limit 1;
      perform pg_temp.expect(pg_temp.call_as(null, r, format('select count(*) from %s', t)), '42501', r || ' select on ' || t);
      perform pg_temp.expect(pg_temp.call_as(null, r, format('insert into %s default values', t), true), '42501', r || ' insert on ' || t);
      perform pg_temp.expect(pg_temp.call_as(null, r, format('update %s set %I = %I', t, c, c), true), '42501', r || ' update on ' || t);
      perform pg_temp.expect(pg_temp.call_as(null, r, format('delete from %s', t), true), '42501', r || ' delete on ' || t);
      perform pg_temp.expect(pg_temp.call_as(null, r, format('truncate %s', t), true), '42501', r || ' truncate on ' || t);
    end loop;
  end loop;
  perform pg_temp.assert(has_function_privilege('authenticated', 'public.get_my_profile()', 'EXECUTE')
                         and not has_schema_privilege('authenticated', 'core', 'USAGE') and not has_schema_privilege('authenticated', 'audit', 'USAGE')
                         and not has_schema_privilege('authenticated', 'private', 'USAGE'),
    'authenticated reaches M002 only through the public commands, not through schemas');
end
$rls_a$;

do $rls_b$
declare
  r text;
  t text;
  c text;
  v_before bigint;
  v_after bigint;
  v_seen text;
begin
  -- Phase B: even with every privilege granted, RLS (forced, no policies) exposes and changes no row.
  foreach r in array pg_temp.roles7() loop
    execute format('grant usage on schema core, audit to %I', r);
    foreach t in array pg_temp.m002_tables() loop
      execute format('grant select, insert, update, delete on %s to %I', t, r);
    end loop;
  end loop;
  foreach r in array pg_temp.roles7() loop
    foreach t in array pg_temp.m002_tables() loop
      execute format('select count(*) from %s', t) into v_before;
      perform pg_temp.assert(v_before > 0, 'fixture row exists in ' || t);
      select a.attname into c from pg_attribute a where a.attrelid = t::regclass and a.attnum > 0 and not a.attisdropped order by a.attnum limit 1;
      v_seen := pg_temp.call_as(null, r, format('select count(*) from %s', t));
      if r = 'service_role' then
        perform pg_temp.assert(v_seen::bigint = v_before, 'service_role (BYPASSRLS) sees the rows of ' || t || ' only because of the temporary grant');
      else
        perform pg_temp.assert(v_seen = '0', r || ' sees no rows of ' || t || ' despite a SELECT grant');
        perform pg_temp.assert(pg_temp.call_as(null, r, format('with u as (update %s set %I = %I returning 1) select count(*) from u', t, c, c), true) = '0', r || ' updates no row of ' || t);
        perform pg_temp.assert(pg_temp.call_as(null, r, format('with d as (delete from %s returning 1) select count(*) from d', t), true) = '0', r || ' deletes no row of ' || t);
      end if;
    end loop;
  end loop;

  foreach r in array pg_temp.roles7() loop
    foreach t in array pg_temp.m002_tables() loop
      execute format('revoke all on %s from %I', t, r);
    end loop;
    execute format('revoke usage on schema core, audit from %I', r);
  end loop;
  for t in select unnest(pg_temp.m002_tables()) loop
    execute format('select count(*) from %s', t) into v_after;
    perform pg_temp.assert(v_after > 0, 'no row of ' || t || ' was removed by the role tests');
  end loop;
  perform pg_temp.assert(not exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
                                      where c.oid = any (array(select unnest(pg_temp.m002_tables())::regclass::oid)) and a.grantee <> c.relowner),
    'temporary test grants were fully revoked');
  perform pg_temp.check_result('m002_rls_role_tests', 'PASS');
end
$rls_b$;

select pg_temp.check_result('m002_verification_complete', 'PASS');

rollback;
