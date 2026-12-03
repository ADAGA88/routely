-- Require an authoritative, currently confirmed Auth phone for Rider/Owner requests.
-- This replaces the existing public decision boundary; it adds no Auth-table grants
-- and does not expose Auth contact data to callers.
do $preflight$
declare
  v_owner name;
begin
  select pg_catalog.pg_get_userbyid(p.proowner)
    into v_owner
    from pg_catalog.pg_proc p
   where p.oid = 'public.request_role_membership(text)'::regprocedure;

  if v_owner is distinct from current_user then
    raise exception 'verified-phone migration must run as the existing function owner %', v_owner
      using errcode = 'insufficient_privilege';
  end if;
  if to_regclass('auth.users') is null then
    raise exception 'auth.users is required for server-side phone verification'
      using errcode = 'object_not_in_prerequisite_state';
  end if;
  if not has_schema_privilege(current_user, 'auth', 'USAGE')
     or not has_column_privilege(current_user, 'auth.users', 'id', 'SELECT')
     or not has_column_privilege(current_user, 'auth.users', 'phone', 'SELECT')
     or not has_column_privilege(current_user, 'auth.users', 'phone_confirmed_at', 'SELECT') then
    raise exception 'existing function owner lacks the required read access to Auth identity and phone verification'
      using errcode = 'insufficient_privilege';
  end if;
end
$preflight$;

create or replace function public.request_role_membership(p_role_code text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_role uuid;
  v_id uuid;
  v_phone_verified boolean;
begin
  if p_role_code is null or p_role_code not in ('rider', 'motorcycle_owner') then
    raise exception 'unknown or non-requestable role' using errcode = 'invalid_parameter_value';
  end if;

  -- This point-in-time check is not serialized against a concurrent Auth phone update.
  select nullif(btrim(u.phone), '') is not null and u.phone_confirmed_at is not null
    into v_phone_verified
    from auth.users u
   where u.id = v_actor;
  if not found then
    raise exception 'authenticated identity not found' using errcode = 'invalid_authorization_specification';
  end if;
  if not coalesce(v_phone_verified, false) then
    raise exception 'a verified phone number is required to request Rider or Motorcycle Owner access'
      using errcode = 'PZ001';
  end if;

  select r.id into v_role
    from core.roles r
   where r.code = p_role_code
     and r.kind = 'customer_facing'
     and r.is_active;
  if v_role is null then
    raise exception 'unknown or non-requestable role' using errcode = 'invalid_parameter_value';
  end if;

  insert into core.user_role_memberships (profile_id, role_id, status)
  values (v_actor, v_role, 'pending')
  returning id into v_id;

  perform private.record_membership_event(v_id, null, 'requested', null, 'pending', v_actor, 'user', null);
  perform private.write_audit(v_actor, 'user', 'role_membership.requested', 'user_role_membership', v_id, null, null,
    jsonb_build_object('role', p_role_code, 'status', 'pending'));
  return v_id;
end;
$$;

do $privileges$
declare
  v_role text;
begin
  if not exists (select 1 from pg_catalog.pg_roles where rolname = 'authenticated') then
    raise exception 'authenticated role is required for the membership request RPC'
      using errcode = 'object_not_in_prerequisite_state';
  end if;

  execute 'revoke all on function public.request_role_membership(text) from public';
  foreach v_role in array array[
    'anon', 'authenticated', 'service_role', 'payments_worker', 'webhook_ingest',
    'reconciliation_worker', 'notification_worker'
  ]
  loop
    if exists (select 1 from pg_catalog.pg_roles where rolname = v_role) then
      execute format('revoke all on function public.request_role_membership(text) from %I', v_role);
    end if;
  end loop;

  for v_role in
    select distinct r.rolname
      from pg_catalog.pg_proc p
      cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
      join pg_catalog.pg_roles r on r.oid = a.grantee
     where p.oid = 'public.request_role_membership(text)'::regprocedure
       and a.privilege_type = 'EXECUTE'
       and a.grantee not in (
         p.proowner,
         (select oid from pg_catalog.pg_roles where rolname = 'authenticated')
       )
  loop
    execute format('revoke all on function public.request_role_membership(text) from %I', v_role);
  end loop;

  execute 'grant execute on function public.request_role_membership(text) to authenticated';
end
$privileges$;
