-- Routely M001 verification. Plain SQL assertions (no pgTAP dependency); any failure raises an exception.
-- Apply 20261128220800_m001_database_foundation.sql first, then run this file as the migration owner.
--
-- A verification mode MUST be chosen in the same session before running (there is no default):
--   set routely.verify_mode = 'supabase';   -- real Supabase project: missing anon/authenticated/
--                                           -- service_role, or an owner other than postgres, FAILS
--   set routely.verify_mode = 'plain';      -- plain PostgreSQL/PGlite: Supabase-specific checks are
--                                           -- SKIPPED and reported with NOTICE 'SKIPPED ...'
-- psql example: PGOPTIONS="-c routely.verify_mode=supabase" psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/m001_foundation_verification.sql
-- Supabase SQL editor: run the `set` statement and this file in one session.
--
-- The file changes execution identity with SET LOCAL ROLE (section 10) and reports each role as
-- EXECUTED, SKIPPED or FAILED (NOTICE lines). A SKIPPED role is NOT verified and never counts as a pass.
-- Every required check also prints one "ROUTELY_CHECK|<id>|PASS" line (plain mode may print |SKIP);
-- CI requires a PASS line for each id and treats any SKIP, SKIPPED or FAILED notice as a failure.
-- In supabase mode every skippable check (platform roles, negative tests) raises instead of skipping.
-- In supabase mode any role that cannot be tested FAILS the run (no silent skips); in plain mode only
-- an absent platform role or a role the session cannot assume may be SKIPPED.
-- Running the section 10 tests on real Supabase. SET ROLE needs the session user to be a member of the
-- target role with the SET option (PostgreSQL 16+), or a superuser. The file never assumes this:
--   * worker roles: the migration owner holds ADMIN OPTION (automatic CREATEROLE grant), so the file
--     grants itself a temporary SET membership, reverts it and rolls everything back;
--   * anon/authenticated/service_role: platform-managed. The file grants nothing on them unless the
--     session user already holds ADMIN OPTION. If `postgres` can already SET ROLE to them (as in the
--     Supabase SQL editor) they are EXECUTED; otherwise supabase mode FAILS and the RLS tests for those
--     roles must be run from a session that can assume them (e.g. a superuser/supabase_admin session on
--     a throwaway project, or the Supabase SQL editor's role switcher), never by granting those roles
--     anything permanent. Nothing is ever granted TO anon, authenticated, service_role or workers
--     beyond the rolled-back test grants of section 10.
-- Everything runs in one transaction that is rolled back.
-- It asserts the M001 baseline: later migrations that legitimately grant access to these schemas or
-- add policies to these tables must update the corresponding expectations.
-- Extension presence is out of scope: M001 installs no extensions and this file does not inspect them.

begin;

create function pg_temp.assert(cond boolean, msg text) returns void
language plpgsql as $$
begin
  if cond is not true then
    raise exception 'M001 verification failed: %', msg;
  end if;
end;
$$;

-- The statement must fail with exactly `expected_state`; when given, also with the named constraint
-- and/or a message matching `msg_like` (for trigger-raised errors, which carry no constraint name).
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
      raise exception 'M001 verification failed: % (expected SQLSTATE %, got % : %)', label, expected_state, got_state, got_msg;
    end if;
    if expected_constraint is not null and got_constraint is distinct from expected_constraint then
      raise exception 'M001 verification failed: % (expected constraint %, got % : %)', label, expected_constraint, got_constraint, got_msg;
    end if;
    if msg_like is not null and got_msg not like msg_like then
      raise exception 'M001 verification failed: % (message % does not match %)', label, got_msg, msg_like;
    end if;
    return;
  end;
  raise exception 'M001 verification failed: % (statement succeeded)', label;
end;
$$;

-- Machine-readable results for CI. Each required check prints exactly one line
-- "ROUTELY_CHECK|<id>|PASS" (or "|SKIP" in plain mode only). A failure is an exception, never a line.
-- .github/workflows/database-security.yml lists the required ids and fails on a missing PASS or any SKIP.
create function pg_temp.check_result(check_id text, status text) returns void
language plpgsql as $$
begin
  raise notice 'ROUTELY_CHECK|%|%', check_id, status;
end;
$$;

-- 0. Mode, platform roles and migration owner.
do $mode$
declare
  mode text := current_setting('routely.verify_mode', true);
  r text;
  owner_info record;
begin
  if mode is null or mode not in ('supabase', 'plain') then
    raise exception 'M001 verification: set routely.verify_mode to ''supabase'' or ''plain'' before running (see file header).';
  end if;

  select rolsuper, rolbypassrls into owner_info from pg_roles where rolname = current_user;
  raise notice 'mode=%, current_user=%, session_user=%, owner superuser=%, owner bypassrls=%',
    mode, current_user, session_user, owner_info.rolsuper, owner_info.rolbypassrls;

  -- The owner must bypass RLS to create fixture rows in the FORCE-RLS tables (no policies exist).
  perform pg_temp.assert(owner_info.rolsuper or owner_info.rolbypassrls,
    'migration owner must be superuser or BYPASSRLS (fixture rows and later maintenance need it)');

  if mode = 'supabase' then
    foreach r in array array['anon', 'authenticated', 'service_role'] loop
      perform pg_temp.assert(exists (select 1 from pg_roles where rolname = r),
        'Supabase mode: required platform role ' || r || ' is missing');
    end loop;
    perform pg_temp.assert(current_user = 'postgres',
      'Supabase mode: expected migration owner is postgres, running as ' || current_user);
    perform pg_temp.assert((select rolbypassrls from pg_roles where rolname = 'service_role'),
      'Supabase mode: service_role is expected to have BYPASSRLS');
    perform pg_temp.check_result('mode_and_platform_roles', 'PASS');
  else
    foreach r in array array['anon', 'authenticated', 'service_role'] loop
      if not exists (select 1 from pg_roles where rolname = r) then
        raise notice 'SKIPPED (plain mode): platform role % is absent; its checks do not run', r;
      end if;
    end loop;
    raise notice 'SKIPPED (plain mode): owner-is-postgres check and service_role BYPASSRLS expectation (stand-in roles are not Supabase roles)';
    perform pg_temp.check_result('mode_and_platform_roles', 'SKIP');
  end if;
end
$mode$;

-- Every schema and M001 table must belong to the migration owner.
select pg_temp.assert(
  not exists (select 1 from pg_namespace n
              where n.nspname in ('core','fleet','dispatch','finance','ops','audit','private')
                and pg_get_userbyid(n.nspowner) <> current_user),
  'internal schemas are owned by the migration owner');
select pg_temp.assert(
  not exists (select 1 from pg_class c
              where c.oid = any (array['finance.currencies'::regclass, 'core.status_catalogs'::regclass,
                                       'dispatch.delivery_status_catalog'::regclass,
                                       'dispatch.delivery_status_transitions'::regclass,
                                       'ops.idempotency_records'::regclass, 'ops.outbox_events'::regclass])
                and pg_get_userbyid(c.relowner) <> current_user),
  'M001 tables are owned by the migration owner');

-- 1. Schemas exist; PUBLIC, client roles and workers have no access to them.
select pg_temp.assert(
  (select count(*) from pg_namespace where nspname in ('core','fleet','dispatch','finance','ops','audit','private')) = 7,
  'all seven internal schemas exist');

select pg_temp.assert(
  not exists (
    select 1 from pg_namespace n, aclexplode(coalesce(n.nspacl, '{}')) a
    where n.nspname in ('core','fleet','dispatch','finance','ops','audit','private')
      and a.grantee = 0),
  'PUBLIC has no privileges on internal schemas');

select pg_temp.assert(
  not exists (
    select 1
    from pg_namespace n
    join pg_roles r on r.rolname in ('anon','authenticated','service_role',
                                     'payments_worker','webhook_ingest','reconciliation_worker','notification_worker')
    where n.nspname in ('core','fleet','dispatch','finance','ops','audit','private')
      and (has_schema_privilege(r.oid, n.oid, 'USAGE') or has_schema_privilege(r.oid, n.oid, 'CREATE'))),
  'no client or worker role has USAGE/CREATE on internal schemas');

-- 2. Worker roles: exist, NOLOGIN, minimal attributes.
select pg_temp.assert(
  (select count(*) from pg_roles
   where rolname in ('payments_worker','webhook_ingest','reconciliation_worker','notification_worker')
     and not rolcanlogin and not rolsuper and not rolbypassrls and not rolcreaterole
     and not rolcreatedb and not rolreplication and not rolinherit) = 4,
  'four worker roles exist with minimal attributes');

-- 3. No table, column, or function privileges for client or worker roles on M001 objects.
select pg_temp.assert(
  not exists (
    select 1
    from pg_roles r
    cross join unnest(array['finance.currencies', 'core.status_catalogs', 'dispatch.delivery_status_catalog',
                            'dispatch.delivery_status_transitions', 'ops.idempotency_records', 'ops.outbox_events']) as t(name)
    where r.rolname in ('anon','authenticated','service_role',
                        'payments_worker','webhook_ingest','reconciliation_worker','notification_worker')
      and (has_table_privilege(r.oid, t.name::regclass, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           or has_any_column_privilege(r.oid, t.name::regclass, 'SELECT,INSERT,UPDATE,REFERENCES'))),
  'no client/worker table or column privileges on M001 tables');

select pg_temp.assert(
  not exists (
    select 1
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname in ('reject_mutation', 'set_updated_at')
      and (has_function_privilege('public', p.oid, 'EXECUTE')
           or exists (select 1 from pg_roles r
                      where r.rolname in ('anon','authenticated','service_role',
                                          'payments_worker','webhook_ingest','reconciliation_worker','notification_worker')
                        and has_function_privilege(r.oid, p.oid, 'EXECUTE')))),
  'no PUBLIC/client/worker EXECUTE on M001 helper functions');

-- Function execution: every function in a Routely schema must be non-executable by PUBLIC. Scope is the
-- seven Routely schemas only (Supabase-managed schemas are never inspected); extension member
-- functions (pg_depend deptype 'e') are excluded because their ACLs belong to the extension.
-- Future functions must `revoke all ... from public` and grant execute only to approved roles.
select pg_temp.assert(
  not exists (
    select 1
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('core','fleet','dispatch','finance','ops','audit','private')
      and not exists (select 1 from pg_depend d
                      where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
      and has_function_privilege('public', p.oid, 'EXECUTE')),
  'no function in a Routely schema is executable by PUBLIC');
select pg_temp.assert(
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'private' and p.proname in ('reject_mutation', 'set_updated_at')) = 2,
  'both M001 helper functions exist (function-scope check is not vacuous)');

-- Function execution, all grantees: no function, procedure or aggregate in a Routely schema may be
-- executable by PUBLIC, anon, authenticated or service_role. There is deliberately no exception list:
-- an approved grant must be added here by a reviewed change. Extension member functions are NOT
-- excluded, so anything installed into a Routely schema must be reviewed. Offenders are reported
-- as "<signature> executable by <grantee>". has_function_privilege covers explicit and inherited grants.
create function pg_temp.routely_function_exec_offenders() returns text
language sql stable as $f$
  select string_agg(format('%s executable by %s', p.oid::regprocedure, g.who), '; '
                    order by p.oid::regprocedure::text, g.who)
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  cross join lateral (
    select 'PUBLIC'::text as who
    where has_function_privilege('public', p.oid, 'EXECUTE')
    union all
    select r.rolname::text
    from pg_roles r
    where r.rolname in ('anon', 'authenticated', 'service_role')
      and has_function_privilege(r.oid, p.oid, 'EXECUTE')
  ) g
  where n.nspname in ('core','fleet','dispatch','finance','ops','audit','private')
$f$;

do $fn_acl$
declare
  mode text := current_setting('routely.verify_mode', true);
  r text;
  missing text[] := array[]::text[];
  offenders text;
begin
  foreach r in array array['anon', 'authenticated', 'service_role'] loop
    if not exists (select 1 from pg_roles where rolname = r) then
      missing := missing || r;
    end if;
  end loop;
  if cardinality(missing) > 0 then
    if mode = 'supabase' then
      raise exception 'M001 verification failed: platform roles missing, function privileges cannot be verified: %', missing;
    end if;
    raise notice 'SKIPPED (plain mode): function EXECUTE checks do not cover absent platform roles: %', missing;
    perform pg_temp.check_result('function_exec_all_grantees', 'SKIP');
    return;
  end if;

  offenders := pg_temp.routely_function_exec_offenders();
  if offenders is not null then
    raise exception 'M001 verification failed: unexpected function EXECUTE in Routely schemas: %', offenders;
  end if;
  perform pg_temp.check_result('function_exec_all_grantees', 'PASS');
end
$fn_acl$;

-- KNOWN RESIDUAL (documented, NOT a passing claim): PostgreSQL's implicit global default grants EXECUTE
-- to PUBLIC on newly created functions, and M001 does not revoke that default. Current protection relies
-- on PUBLIC/client roles having no USAGE on the Routely schemas and on the check above for existing
-- functions; a future function is only caught when this file runs after its migration.
--
-- Negative tests: the same detector must report an explicit EXECUTE grant to each grantee. The probe
-- function and its grant are created inside a sub-transaction that is deliberately rolled back (sentinel
-- error RT001), so nothing persists even before the file's final rollback. In supabase mode a missing
-- platform role fails; only plain mode may skip, and it prints a SKIP result line.
create function pg_temp.neg_function_exec_detected(grantee text) returns void
language plpgsql as $$
declare
  mode text := current_setting('routely.verify_mode', true);
  check_id text := 'neg_function_exec_' || lower(grantee);
  grantee_sql text;
  detected text;
  got text;
  expected text;
begin
  if grantee not in ('PUBLIC', 'anon', 'authenticated', 'service_role') then
    raise exception 'M001 verification failed: unknown negative-test grantee %', grantee;
  end if;
  if grantee <> 'PUBLIC' and not exists (select 1 from pg_roles where rolname = grantee) then
    if mode = 'supabase' then
      raise exception 'M001 verification failed: platform role % is missing, its negative test cannot run', grantee;
    end if;
    raise notice 'SKIPPED (plain mode): negative function EXECUTE test for absent role %', grantee;
    perform pg_temp.check_result(check_id, 'SKIP');
    return;
  end if;
  grantee_sql := case when grantee = 'PUBLIC' then 'public' else quote_ident(grantee) end;

  begin
    create function private.m001_neg_client_fn() returns int language sql as 'select 1';
    revoke all on function private.m001_neg_client_fn() from public;
    execute format('grant execute on function private.m001_neg_client_fn() to %s', grantee_sql);
    detected := pg_temp.routely_function_exec_offenders();
    raise exception 'rollback negative test' using errcode = 'RT001';
  exception when sqlstate 'RT001' then
    null;
  end;

  -- The exact set of grantees reported for the probe, in byte order. A grant to PUBLIC is effective for
  -- every role, so the detector must report all four; a grant to one client role must report only that role.
  select string_agg(t.m[1], ',' order by t.m[1] collate "C") into got
  from regexp_matches(coalesce(detected, ''),
                      'private\.m001_neg_client_fn\(\) executable by ([A-Za-z_]+)', 'g') as t(m);
  expected := case when grantee = 'PUBLIC' then 'PUBLIC,anon,authenticated,service_role' else grantee end;
  perform pg_temp.assert(got is not distinct from expected,
    format('negative: an explicit EXECUTE grant to %s reports exactly {%s} (got {%s}; detector output: %s)',
           grantee, expected, coalesce(got, 'nothing'), coalesce(detected, 'nothing')));
  perform pg_temp.assert(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                                     where n.nspname = 'private' and p.proname = 'm001_neg_client_fn'),
    'negative: the probe function was rolled back');
  perform pg_temp.check_result(check_id, 'PASS');
end;
$$;
select pg_temp.neg_function_exec_detected('PUBLIC');
select pg_temp.neg_function_exec_detected('anon');
select pg_temp.neg_function_exec_detected('authenticated');
select pg_temp.neg_function_exec_detected('service_role');

-- The public schema ACL is Supabase-managed and M001 does not change it. Detect unexpected CREATE.
do $public_acl$
declare
  mode text := current_setting('routely.verify_mode', true);
  offenders text;
begin
  select string_agg(who, ', ' order by who) into offenders
  from (
    select 'PUBLIC' as who
    where exists (select 1 from pg_namespace n, aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
                  where n.nspname = 'public' and a.grantee = 0 and a.privilege_type = 'CREATE')
    union all
    select r.rolname::text
    from pg_roles r
    where r.rolname in ('anon','authenticated','service_role') and has_schema_privilege(r.oid, 'public', 'CREATE')
  ) x;
  if offenders is not null then
    if mode = 'supabase' then
      raise exception 'M001 verification failed: unexpected CREATE on schema public for: %. M001 does not change the public ACL; resolve this deliberately.', offenders;
    else
      raise notice 'WARNING (plain mode): unexpected CREATE on schema public for: %', offenders;
    end if;
  end if;
end
$public_acl$;

-- 4. Default privileges (catalog inspection; probes created by the current owner, rolled back).
--    Probes cover two internal schemas for tables, identity sequences and functions. `public` is not
--    probed: its defaults are Supabase-managed and M001 does not change them.
do $defaults$
declare
  s text;
  bad bigint;
begin
  foreach s in array array['finance', 'private'] loop
    execute format('create table %I.m001_probe_t (id int generated always as identity)', s);
    execute format('create function %I.m001_probe_fn() returns int language sql as ''select 1''', s);
    select count(*) into bad
    from pg_class c,
         aclexplode(coalesce(c.relacl, acldefault((case when c.relkind = 'S' then 'S' else 'r' end)::"char", c.relowner))) a
    where c.relnamespace = s::regnamespace and c.relname like 'm001_probe_t%' and a.grantee <> c.relowner;
    perform pg_temp.assert(bad = 0, format('new table/sequence in %s has grants beyond the owner', s));
    -- PostgreSQL's implicit PUBLIC EXECUTE on new functions cannot be removed by schema-scoped defaults;
    -- it is unreachable because PUBLIC has no schema USAGE (asserted in section 1) and every function
    -- is checked for PUBLIC EXECUTE above. Here only non-PUBLIC grantees are inspected.
    select count(*) into bad
    from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f'::"char", p.proowner))) a
    where p.pronamespace = s::regnamespace and p.proname = 'm001_probe_fn' and a.grantee not in (p.proowner, 0);
    perform pg_temp.assert(bad = 0, format('new function in %s is executable by a non-owner role other than PUBLIC', s));
    execute format('drop function %I.m001_probe_fn()', s);
    execute format('drop table %I.m001_probe_t', s);
  end loop;

  -- Only the owner's schema-scoped defaults in Routely schemas are in scope. Global defaults and
  -- defaults in public/storage and other platform schemas are Supabase-managed and not inspected.
  select count(*) into bad
  from pg_default_acl d, aclexplode(d.defaclacl) a
  where d.defaclrole = (select oid from pg_roles where rolname = current_user)
    and d.defaclnamespace in (select oid from pg_namespace
                              where nspname in ('core','fleet','dispatch','finance','ops','audit','private'))
    and (a.grantee = 0
         or a.grantee in (select oid from pg_roles where rolname in ('anon','authenticated','service_role')));
  perform pg_temp.assert(bad = 0, 'default ACLs of the migration owner in Routely schemas grant nothing to PUBLIC, anon, authenticated or service_role');
end
$defaults$;

-- Negative tests for the function-scope and public-ACL checks (the detectors must actually fire).
do $neg_acl$
declare
  found boolean;
  mode text := current_setting('routely.verify_mode', true);
begin
  create function private.m001_neg_fn() returns int language sql as 'select 1';
  select exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname = 'm001_neg_fn' and has_function_privilege('public', p.oid, 'EXECUTE')) into found;
  perform pg_temp.assert(found, 'negative: a new private function with default ACL is detected as PUBLIC-executable');
  revoke all on function private.m001_neg_fn() from public;
  select exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname = 'm001_neg_fn' and has_function_privilege('public', p.oid, 'EXECUTE')) into found;
  perform pg_temp.assert(not found, 'negative: explicit revoke clears the PUBLIC EXECUTE detection');
  drop function private.m001_neg_fn();

  begin
    grant create on schema public to public;
    select exists (select 1 from pg_namespace n, aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
                   where n.nspname = 'public' and a.grantee = 0 and a.privilege_type = 'CREATE') into found;
    if found then
      revoke create on schema public from public;
      raise notice 'EXECUTED negative public-ACL detection (temporary grant reverted; transaction is rolled back)';
      perform pg_temp.check_result('neg_public_schema_acl', 'PASS');
    else
      if mode = 'supabase' then
        raise exception 'M001 verification failed: the session cannot grant on schema public, so the public-ACL negative test could not execute';
      end if;
      raise notice 'SKIPPED negative public-ACL detection: the session cannot grant on schema public (owned by %)',
        (select pg_get_userbyid(nspowner) from pg_namespace where nspname = 'public');
      perform pg_temp.check_result('neg_public_schema_acl', 'SKIP');
    end if;
  exception when insufficient_privilege then
    if mode = 'supabase' then
      raise exception 'M001 verification failed: the session cannot alter the public schema ACL, so the public-ACL negative test could not execute';
    end if;
    raise notice 'SKIPPED negative public-ACL detection: the session cannot alter the public schema ACL';
    perform pg_temp.check_result('neg_public_schema_acl', 'SKIP');
  end;
end
$neg_acl$;

-- 5. Currency foundation: NGN only, immutable identity, minor-unit convention.
select pg_temp.assert((select count(*) from finance.currencies) = 1, 'exactly one currency seeded');
select pg_temp.assert(
  exists (select 1 from finance.currencies where code = 'NGN' and minor_unit_exponent = 2 and is_transactable),
  'NGN seeded as transactable with exponent 2');
select pg_temp.assert_fails($$insert into finance.currencies (code, name, minor_unit_exponent) values ('ngn', 'bad', 2)$$,
  '23514', 'currencies_code_format', null, 'lowercase currency code rejected');
select pg_temp.assert_fails($$insert into finance.currencies (code, name, minor_unit_exponent) values ('USD', 'bad', -1)$$,
  '23514', 'currencies_exponent_nonnegative', null, 'negative exponent rejected');
select pg_temp.assert_fails($$delete from finance.currencies where code = 'NGN'$$,
  '23001', null, 'DELETE on finance.currencies is not permitted%', 'currency delete rejected by trigger');
select pg_temp.assert_fails($$truncate finance.currencies$$,
  '23001', null, 'TRUNCATE on finance.currencies is not permitted%', 'currency truncate rejected by trigger');
select pg_temp.assert_fails($$update finance.currencies set minor_unit_exponent = 3 where code = 'NGN'$$,
  '23001', null, 'UPDATE on finance.currencies is not permitted%', 'currency exponent change rejected by trigger');
select pg_temp.assert_fails($$update finance.currencies set code = 'XXX' where code = 'NGN'$$,
  '23001', null, 'UPDATE on finance.currencies is not permitted%', 'currency code change rejected by trigger');

-- 6. Delivery status catalogue.
select pg_temp.assert((select count(*) from dispatch.delivery_status_catalog) = 15, 'fifteen delivery statuses');
select pg_temp.assert(
  not exists (select 1 from dispatch.delivery_status_catalog where code = 'ProofPending')
  and not exists (select 1 from dispatch.delivery_status_transitions
                  where from_status = 'ProofPending' or to_status = 'ProofPending'),
  'ProofPending is not a status or transition endpoint');
select pg_temp.assert(
  (select array_agg(code order by code) from dispatch.delivery_status_catalog where is_terminal)
    = array['Cancelled','Completed','Expired','Failed','Returned'],
  'terminal statuses are exactly Completed, Returned, Cancelled, Expired, Failed');
select pg_temp.assert(
  (select array_agg(code order by code) from dispatch.delivery_status_catalog where not is_terminal)
    = array['Assigned','AtDropoff','AtPickup','InTransit','PickedUp','Requested','ReturnPending','Scheduled','Searching','ToPickup'],
  'non-terminal statuses are as approved');
select pg_temp.assert((select count(*) from dispatch.delivery_status_transitions) = 20, 'twenty transitions seeded');
select pg_temp.assert(
  not exists (select 1 from dispatch.delivery_status_transitions t
              join dispatch.delivery_status_catalog c on c.code = t.from_status where c.is_terminal),
  'no transition leaves a terminal status');
select pg_temp.assert(
  not exists (select 1 from dispatch.delivery_status_transitions
              where to_status = 'Failed' and from_status not in ('ToPickup','AtPickup')),
  'Failed is reachable only from ToPickup and AtPickup');
select pg_temp.assert(
  not exists (select 1 from dispatch.delivery_status_transitions
              where from_status in ('PickedUp','InTransit','AtDropoff','ReturnPending')
                and to_status in ('Failed','Cancelled')),
  'no Failed/Cancelled transition after pickup');
select pg_temp.assert(
  exists (select 1 from dispatch.delivery_status_transitions where from_status = 'InTransit' and to_status = 'ReturnPending')
  and exists (select 1 from dispatch.delivery_status_transitions where from_status = 'AtDropoff' and to_status = 'ReturnPending')
  and exists (select 1 from dispatch.delivery_status_transitions where from_status = 'AtDropoff' and to_status = 'Completed')
  and exists (select 1 from dispatch.delivery_status_transitions where from_status = 'ReturnPending' and to_status = 'Returned'),
  'completion and return transitions exist');
select pg_temp.assert_fails($$insert into dispatch.delivery_status_catalog (code, is_terminal, sort_order) values ('ProofPending', false, 999)$$,
  '23514', 'delivery_status_catalog_no_proof_pending', null, 'ProofPending cannot be added to the catalogue');
select pg_temp.assert_fails($$insert into dispatch.delivery_status_transitions (from_status, to_status, from_is_terminal) values ('Completed','Requested', true)$$,
  '23514', 'delivery_status_transitions_from_non_terminal', null, 'transition out of a terminal status rejected');
select pg_temp.assert_fails($$insert into dispatch.delivery_status_transitions (from_status, to_status) values ('Requested','Requested')$$,
  '23514', 'delivery_status_transitions_no_self', null, 'self transition rejected');
select pg_temp.assert_fails($$insert into dispatch.delivery_status_transitions (from_status, to_status) values ('Requested','Nonexistent')$$,
  '23503', 'delivery_status_transitions_to_fkey', null, 'transition to unknown status rejected');
select pg_temp.assert_fails($$update dispatch.delivery_status_catalog set is_terminal = true where code = 'Requested'$$,
  '23001', null, 'UPDATE on dispatch.delivery_status_catalog is not permitted%', 'catalogue update rejected by trigger');
select pg_temp.assert_fails($$delete from dispatch.delivery_status_transitions$$,
  '23001', null, 'DELETE on dispatch.delivery_status_transitions is not permitted%', 'transition delete rejected by trigger');
select pg_temp.assert_fails($$truncate dispatch.delivery_status_catalog cascade$$,
  '23001', null, 'TRUNCATE on dispatch.%is not permitted%', 'catalogue truncate rejected by trigger');

-- 7. Idempotency, outbox and generic status catalogue constraints.
select pg_temp.assert_fails(
  $$insert into ops.idempotency_records (scope, key, request_hash, expires_at) values ('s','k','h', now() - interval '1 day')$$,
  '23514', 'idempotency_records_expiry_after_creation', null, 'idempotency expiry must be in the future');
insert into ops.idempotency_records (scope, key, request_hash, expires_at) values ('s','k','h', now() + interval '1 day');
select pg_temp.assert_fails(
  $$insert into ops.idempotency_records (scope, key, request_hash, expires_at) values ('s','k','h2', now() + interval '1 day')$$,
  '23505', 'idempotency_records_scope_key_key', null, 'duplicate (scope, key) rejected');
select pg_temp.assert_fails(
  $$insert into ops.outbox_events (event_type, aggregate_type, aggregate_id, status) values ('e','a', gen_random_uuid(), 'bogus')$$,
  '23514', 'outbox_events_status_valid', null, 'outbox status vocabulary enforced');
select pg_temp.assert_fails(
  $$insert into ops.outbox_events (event_type, aggregate_type, aggregate_id, payload) values ('e','a', gen_random_uuid(), '[]'::jsonb)$$,
  '23514', 'outbox_events_payload_is_object', null, 'outbox payload must be an object');
select pg_temp.assert_fails(
  $$insert into ops.outbox_events (event_type, aggregate_type, aggregate_id, status) values ('e','a', gen_random_uuid(), 'delivered')$$,
  '23514', 'outbox_events_processed_matches_status', null, 'delivered outbox event requires processed_at');
insert into core.status_catalogs (catalog, code) values ('m001_probe', 'Probe');
select pg_temp.assert_fails($$update core.status_catalogs set is_terminal = true where catalog = 'm001_probe'$$,
  '23001', null, 'UPDATE on core.status_catalogs is not permitted%', 'status_catalogs update rejected by trigger');

-- 8. RLS enabled and forced on every M001 table, and no policies on them.
select pg_temp.assert(
  (select count(*) from pg_class c
   where c.oid = any (array['finance.currencies'::regclass, 'core.status_catalogs'::regclass,
                            'dispatch.delivery_status_catalog'::regclass,
                            'dispatch.delivery_status_transitions'::regclass,
                            'ops.idempotency_records'::regclass, 'ops.outbox_events'::regclass])
     and c.relrowsecurity and c.relforcerowsecurity) = 6,
  'RLS enabled and forced on all six M001 tables');
select pg_temp.assert(
  not exists (select 1 from pg_policies
              where (schemaname, tablename) in (('finance','currencies'), ('core','status_catalogs'),
                                                ('dispatch','delivery_status_catalog'),
                                                ('dispatch','delivery_status_transitions'),
                                                ('ops','idempotency_records'), ('ops','outbox_events'))),
  'no RLS policies (so no permissive placeholders) exist on M001 tables');

-- 9. Scope guard: M001 must not contain later-migration business tables.
select pg_temp.assert(
  not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
              where n.nspname in ('core','fleet','dispatch','finance','ops','audit')
                and c.relkind in ('r','p')
                and c.relname in ('profiles','deliveries','parcels','payment_intents','ledger_accounts',
                                  'ledger_transactions','provider_events','refunds','organizations')),
  'no business tables from later migrations');

-- 9b. Worker-role membership in BOTH directions (same rules as the migration, section 2).
--     Direction 1: a worker is never a member of another role.
--     Direction 2: no role is a member of a worker, except the migration owner with ADMIN OPTION
--     (the automatic grant PostgreSQL 16+ gives a CREATEROLE creator).
create function pg_temp.worker_parent_roles(w text) returns text
language sql as $$
  select string_agg(g.rolname, ', ' order by g.rolname)
  from pg_auth_members m
  join pg_roles g on g.oid = m.roleid
  join pg_roles wr on wr.oid = m.member
  where wr.rolname = w
$$;
create function pg_temp.worker_unexpected_members(w text) returns text
language sql as $$
  select string_agg(mr.rolname, ', ' order by mr.rolname)
  from pg_auth_members m
  join pg_roles mr on mr.oid = m.member
  join pg_roles wr on wr.oid = m.roleid
  where wr.rolname = w
    and not (mr.rolname = current_user and m.admin_option)
$$;
select pg_temp.assert(
  (select count(*) from pg_roles
   where rolname in ('payments_worker','webhook_ingest','reconciliation_worker','notification_worker')) = 4,
  'membership checks cover four existing worker roles');
select pg_temp.assert(
  not exists (select 1 from unnest(array['payments_worker','webhook_ingest','reconciliation_worker','notification_worker']) w
              where pg_temp.worker_parent_roles(w) is not null),
  'direction 1: worker roles are not members of any other role');
select pg_temp.assert(
  not exists (select 1 from unnest(array['payments_worker','webhook_ingest','reconciliation_worker','notification_worker']) w
              where pg_temp.worker_unexpected_members(w) is not null),
  'direction 2: no unexpected role is a member of a worker role (migration owner with ADMIN OPTION excepted)');

-- 9c. Negative tests: each unexpected membership is detected (roles/grants are rolled back at the end).
create role m001_probe_parent nologin;
create role m001_probe_login nologin;
grant m001_probe_parent to payments_worker;            -- worker -> parent (direction 1)
select pg_temp.assert(pg_temp.worker_parent_roles('payments_worker') = 'm001_probe_parent',
  'negative: worker membership in another role is detected');
revoke m001_probe_parent from payments_worker;
select pg_temp.assert(pg_temp.worker_parent_roles('payments_worker') is null, 'negative cleanup: direction 1 cleared');

grant webhook_ingest to m001_probe_login;              -- member -> worker (direction 2)
select pg_temp.assert(pg_temp.worker_unexpected_members('webhook_ingest') = 'm001_probe_login',
  'negative: another role being a member of a worker is detected');
revoke webhook_ingest from m001_probe_login;
select pg_temp.assert(pg_temp.worker_unexpected_members('webhook_ingest') is null, 'negative cleanup: direction 2 cleared');

-- 9d. Schema ownership (same rule as the migration) and its negative test.
create function pg_temp.schema_owner_violations(schemas text[]) returns text
language sql as $$
  select string_agg(n.nspname, ', ' order by n.nspname)
  from pg_namespace n
  where n.nspname = any (schemas)
    and n.nspowner <> (select oid from pg_roles where rolname = current_user)
$$;
select pg_temp.assert(
  pg_temp.schema_owner_violations(array['core','fleet','dispatch','finance','ops','audit','private']) is null,
  'all Routely schemas are owned by the migration owner');
-- PostgreSQL 16+: CREATE SCHEMA ... AUTHORIZATION needs the creator to be able to SET ROLE to the target.
-- The migration owner only holds the automatic ADMIN OPTION on the probe role it just created, so it
-- grants itself a temporary SET membership (reverted below; the whole file is also rolled back).
grant m001_probe_parent to current_user with set true;
do $owner_neg$
begin
  begin
    create schema m001_probe_schema authorization m001_probe_parent;
  exception when insufficient_privilege then
    if current_setting('routely.verify_mode', true) = 'supabase' then
      raise exception 'M001 verification failed: owner cannot create a schema owned by another role, so the schema-owner negative test could not execute (%)', sqlerrm;
    end if;
    raise notice 'SKIPPED schema-owner negative test: owner cannot create a schema owned by another role (%)', sqlerrm;
    perform pg_temp.check_result('neg_schema_owner', 'SKIP');
    return;
  end;
  perform pg_temp.assert(pg_temp.schema_owner_violations(array['m001_probe_schema']) = 'm001_probe_schema',
    'negative: a schema with a foreign owner is detected');
  raise notice 'EXECUTED schema-owner negative test';
  perform pg_temp.check_result('neg_schema_owner', 'PASS');
  drop schema m001_probe_schema;
end
$owner_neg$;
revoke m001_probe_parent from current_user;
select pg_temp.assert(
  not exists (select 1 from pg_auth_members m
              where m.roleid = 'm001_probe_parent'::regrole
                and m.member = (select oid from pg_roles where rolname = current_user)
                and m.set_option),
  'temporary SET membership in m001_probe_parent was reverted');
drop role m001_probe_login;
drop role m001_probe_parent;

-- 10. Behaviour as non-owner roles (execution identity is genuinely changed with SET LOCAL ROLE).
--     Fixture rows exist in every table, so "zero rows" can only come from RLS, not emptiness.
insert into ops.outbox_events (event_type, aggregate_type, aggregate_id) values ('m001.probe', 'probe', gen_random_uuid());

do $rls$
declare
  roles text[] := array['anon', 'authenticated', 'service_role',
                        'payments_worker', 'webhook_ingest', 'reconciliation_worker', 'notification_worker'];
  tbls text[] := array['finance.currencies', 'core.status_catalogs', 'dispatch.delivery_status_catalog',
                       'dispatch.delivery_status_transitions', 'ops.idempotency_records', 'ops.outbox_events'];
  dml text[] := array['select count(*) from %s', 'insert into %s default values',
                      'update %s set created_at = created_at', 'delete from %s'];
  r text;
  t text;
  sch text;
  q text;
  who text;
  st text;
  n bigint;
  owner_n bigint;
  bypass boolean;
  tested integer := 0;
  skipped integer := 0;
  mode text := current_setting('routely.verify_mode', true);
  set_priv text := case when current_setting('server_version_num')::int >= 160000 then 'SET' else 'MEMBER' end;
  can_set boolean;
  has_admin boolean;
  granted boolean;
begin
  foreach r in array roles loop
    select rolbypassrls into bypass from pg_roles where rolname = r;
    if bypass is null then
      if mode = 'supabase' or r in ('payments_worker', 'webhook_ingest', 'reconciliation_worker', 'notification_worker') then
        raise exception 'FAILED role %: role is absent, so its RLS tests cannot execute (not allowed in this mode/for worker roles)', r;
      end if;
      skipped := skipped + 1;
      raise notice 'SKIPPED role % (absent; plain mode only). NOT verified, NOT counted as passed', r;
      continue;
    end if;
    -- service_role is expected to bypass RLS on Supabase (asserted in section 0); no other role may.
    if r <> 'service_role' then
      perform pg_temp.assert(not bypass, format('role %s must not have BYPASSRLS', r));
    end if;

    -- SET ROLE needs, for a non-superuser session user, membership in the target role with the SET
    -- option (PostgreSQL 16+; plain membership before 16). The owner cannot be assumed to hold it.
    -- Only if the owner holds ADMIN OPTION on the role is the membership granted TEMPORARILY here
    -- (reverted below and rolled back with the transaction). Nothing is ever granted to the roles.
    granted := false;
    execute format('select pg_has_role(session_user, %L, %L)', r, set_priv) into can_set;
    if not can_set then
      select exists (select 1 from pg_auth_members m
                     where m.roleid = (select oid from pg_roles where rolname = r)
                       and m.member = (select oid from pg_roles where rolname = session_user)
                       and m.admin_option) into has_admin;
      if has_admin then
        execute format('grant %I to %I%s', r, session_user, case when set_priv = 'SET' then ' with set true' else '' end);
        granted := true;
        execute format('select pg_has_role(session_user, %L, %L)', r, set_priv) into can_set;
      end if;
    end if;
    if not can_set then
      if mode = 'supabase' then
        raise exception 'FAILED role %: session user % cannot SET ROLE to it and holds no ADMIN OPTION to grant that temporarily. The RLS tests could not execute. Run them from a session that can assume the role (see file header).', r, session_user;
      end if;
      skipped := skipped + 1;
      raise notice 'SKIPPED role % (session user % cannot SET ROLE to it). NOT verified, NOT counted as passed', r, session_user;
      continue;
    end if;

    foreach t in array tbls loop
      sch := split_part(t, '.', 1);
      execute format('select count(*) from %s', t) into owner_n;
      perform pg_temp.assert(owner_n > 0, format('fixture: %s has rows as owner', t));

      -- Phase A: original grants. Every statement must be denied with insufficient_privilege (42501).
      foreach q in array dml loop
        execute format('set local role %I', r);
        select current_user into who;
        st := null;
        begin
          execute format(q, t);
        exception when others then
          st := sqlstate;
        end;
        reset role;
        perform pg_temp.assert(who = r, format('execution identity changed to %s (got %s)', r, who));
        perform pg_temp.assert(st = '42501',
          format('role %s: [%s] on %s expected 42501 under original grants, got %s', r, format(q, t), t, coalesce(st, 'success')));
      end loop;

      -- Phase B: grant only what is needed to reach the RLS layer (schema USAGE + table SELECT).
      execute format('grant usage on schema %I to %I', sch, r);
      execute format('grant select on %s to %I', t, r);
      execute format('set local role %I', r);
      select current_user into who;
      execute format('select count(*) from %s', t) into n;
      reset role;
      perform pg_temp.assert(who = r, format('execution identity changed to %s (got %s)', r, who));
      if bypass then
        perform pg_temp.assert(n = owner_n, format('role %s (BYPASSRLS) sees all %s rows of %s, got %s', r, owner_n, t, n));
      else
        perform pg_temp.assert(n = 0, format('role %s sees 0 rows of %s through RLS with no policy, got %s', r, t, n));
      end if;
      -- A SELECT-only grant must not allow writes either.
      execute format('set local role %I', r);
      st := null;
      begin
        execute format('delete from %s', t);
      exception when others then
        st := sqlstate;
      end;
      reset role;
      perform pg_temp.assert(st = '42501', format('role %s: DELETE on %s still denied with SELECT-only grant, got %s', r, t, coalesce(st, 'success')));
      execute format('revoke select on %s from %I', t, r);
      execute format('revoke usage on schema %I from %I', sch, r);
    end loop;
    if granted then
      execute format('revoke %I from %I', r, session_user);
      execute format('select pg_has_role(session_user, %L, %L)', r, set_priv) into can_set;
      perform pg_temp.assert(not can_set, format('temporary SET membership in %s was reverted', r));
    end if;
    tested := tested + 1;
    raise notice 'EXECUTED non-owner access and RLS tests as role % (rolbypassrls=%): % tables', r, bypass, array_length(tbls, 1);
  end loop;
  raise notice 'RLS role tests: EXECUTED %, SKIPPED % (skipped roles are NOT verified), FAILED 0, of % roles', tested, skipped, array_length(roles, 1);
  if mode = 'supabase' then
    perform pg_temp.assert(tested = array_length(roles, 1) and skipped = 0,
      'Supabase mode: every required role/RLS test must be EXECUTED');
    perform pg_temp.check_result('rls_role_tests', 'PASS');
  else
    perform pg_temp.check_result('rls_role_tests', 'SKIP');
  end if;
exception when others then
  raise notice 'FAILED role % (tables so far: %): %', r, t, sqlerrm;
  raise;
end
$rls$;

-- Every temporary grant above is also reverted explicitly, and the whole transaction is rolled back.
select pg_temp.assert(
  not exists (
    select 1 from pg_roles r
    cross join unnest(array['finance.currencies', 'core.status_catalogs', 'dispatch.delivery_status_catalog',
                            'dispatch.delivery_status_transitions', 'ops.idempotency_records', 'ops.outbox_events']) as t(name)
    where r.rolname in ('anon','authenticated','service_role','payments_worker','webhook_ingest',
                        'reconciliation_worker','notification_worker')
      and (has_table_privilege(r.oid, t.name::regclass, 'SELECT')
           or has_schema_privilege(r.oid, split_part(t.name, '.', 1), 'USAGE'))),
  'test-only grants were reverted');

select pg_temp.check_result('verification_complete', 'PASS');

rollback;
