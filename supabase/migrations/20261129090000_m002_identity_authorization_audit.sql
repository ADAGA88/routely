-- Routely M002: identity, profiles, authorization and security audit.
-- Depends on M001 (schemas, private.reject_mutation, private.set_updated_at, default-deny baseline).
-- Design reference: docs/architecture/database-schema-blueprint.md (sections 2.1, 2.2, 2.11, 8.1) and
-- docs/architecture/backend-security-architecture.md (sections 5, 11.2).
--
-- SCOPE. Profiles linked 1:1 to Supabase Auth identities; verified contact points synchronised from Auth;
-- customer-facing role memberships (Customer, Rider, Motorcycle Owner); internal staff memberships and a
-- permission catalogue (sole source of internal staff authorization); security audit log with a transactional
-- export outbox; one-time operator-run first-administrator provisioning.
-- NOT IN SCOPE (deferred, see docs): organizations and their administrators, Agent profiles and assignments,
-- rider/owner onboarding and verification, motorcycles, dispatch, payments, onboarding_progress,
-- legal_holds, a separate sensitive_data_access_records table, the storage registry, the audit exporter.
--
-- EXECUTION OWNER AND TRANSACTION HANDLING: same as M001 (runs as `postgres`; one implicit transaction under
-- Supabase CLI v3.4.0, so a failure leaves nothing behind). No extension is installed: effective-dating uses
-- partial unique indexes on live rows instead of exclusion constraints, so btree_gist is not needed here.
--
-- ACCESS MODEL. No grant of any kind is made on any table or on any Routely schema to a client or worker
-- role. Every M002 table has RLS enabled and forced and no policies (default deny). Client access is only
-- through the 14 narrowly scoped SECURITY DEFINER commands/reads in `public` listed in section 13, each
-- with an empty search_path, an internal caller check against live database state, EXECUTE revoked from
-- PUBLIC/anon/service_role and granted to `authenticated` only. JWT role claims and user metadata are never
-- consulted: only the verified Auth subject (auth.uid()) identifies the caller.
-- service_role and postgres bypass RLS, so every definer function validates the real caller itself and
-- service_role holds no EXECUTE on any of them.
--
-- PROVISIONAL CONTENT. The role, permission and role-permission seeds below are a minimal least-privilege
-- starting catalogue, not approved business policy. See docs/architecture/database-schema-blueprint.md.

-- ---------------------------------------------------------------------------
-- 1. Roles, permissions and role-permission mappings (blueprint 2.1)
-- ---------------------------------------------------------------------------
create table core.roles (
  id uuid not null default gen_random_uuid(),
  code text not null,
  kind text not null,
  display_name text not null,
  is_active boolean not null default true,
  requires_second_approval boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint roles_pkey primary key (id),
  constraint roles_code_key unique (code),
  constraint roles_id_kind_key unique (id, kind),
  constraint roles_code_format check (code ~ '^[a-z][a-z_]*$'),
  constraint roles_kind_valid check (kind in ('customer_facing', 'internal_staff')),
  constraint roles_display_name_not_blank check (btrim(display_name) <> ''),
  constraint roles_second_approval_staff_only check (kind = 'internal_staff' or not requires_second_approval)
);
comment on table core.roles is
  'Role catalogue. kind separates customer-facing roles (user_role_memberships) from internal staff roles (internal_staff_memberships). Rows are never deleted; code and kind never change.';

create table core.permissions (
  id uuid not null default gen_random_uuid(),
  code text not null,
  domain text not null,
  description text not null,
  is_sensitive boolean not null default false,
  is_high_privilege boolean not null default false,
  is_delegable boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint permissions_pkey primary key (id),
  constraint permissions_code_key unique (code),
  constraint permissions_code_format check (code ~ '^[a-z][a-z_]*(\.[a-z][a-z_]*)+$'),
  constraint permissions_domain_format check (domain ~ '^[a-z][a-z_]*$'),
  constraint permissions_description_not_blank check (btrim(description) <> ''),
  constraint permissions_high_privilege_is_sensitive check (is_sensitive or not is_high_privilege)
);
comment on table core.permissions is
  'Permission catalogue. is_delegable: a holder may include this permission in a staff role it grants to someone else. Rows are never deleted; code never changes.';

create table core.role_permissions (
  role_id uuid not null,
  permission_id uuid not null,
  valid_from timestamptz not null default now(),
  valid_until timestamptz,
  created_at timestamptz not null default now(),
  constraint role_permissions_pkey primary key (role_id, permission_id, valid_from),
  constraint role_permissions_role_fkey foreign key (role_id) references core.roles (id) on delete restrict,
  constraint role_permissions_permission_fkey foreign key (permission_id) references core.permissions (id) on delete restrict,
  constraint role_permissions_window_valid check (valid_until is null or valid_until > valid_from)
);
comment on table core.role_permissions is
  'Effective-dated role-to-permission mapping. Overlapping windows are harmless (a permission is held if any window is current). Rows are never deleted; only valid_until may be set, once.';
create index role_permissions_permission_idx on core.role_permissions (permission_id);

create table audit.retention_classes (
  id uuid not null default gen_random_uuid(),
  code text not null,
  description text not null,
  retention_period interval,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint retention_classes_pkey primary key (id),
  constraint retention_classes_code_key unique (code),
  constraint retention_classes_code_format check (code ~ '^[a-z][a-z0-9_]*$'),
  constraint retention_classes_description_not_blank check (btrim(description) <> ''),
  constraint retention_classes_period_positive check (retention_period is null or retention_period > interval '0')
);
comment on table audit.retention_classes is
  'Retention classes (dependency of the M003 storage registry). Intentionally empty: no class or period is approved. retention_period stays NULL until a policy is approved.';

-- ---------------------------------------------------------------------------
-- 2. Profiles and contact points (blueprint 2.2)
-- ---------------------------------------------------------------------------
create table core.profiles (
  id uuid not null,
  display_name text,
  given_name text,
  family_name text,
  preferred_locale text,
  account_status text not null default 'active',
  onboarding_status text not null default 'not_started',
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint profiles_pkey primary key (id),
  -- ON DELETE RESTRICT: an Auth user that has a profile cannot be hard-deleted. This is a safety
  -- barrier, NOT account deletion. Deletion/erasure needs an approved design (retention, anonymisation).
  constraint profiles_auth_user_fkey foreign key (id) references auth.users (id) on delete restrict,
  constraint profiles_account_status_valid check (account_status in ('active', 'suspended')),
  constraint profiles_onboarding_status_valid check (onboarding_status in ('not_started', 'in_progress', 'completed')),
  constraint profiles_display_name_valid check (display_name is null or (btrim(display_name) <> '' and char_length(display_name) <= 100)),
  constraint profiles_given_name_valid check (given_name is null or (btrim(given_name) <> '' and char_length(given_name) <= 100)),
  constraint profiles_family_name_valid check (family_name is null or (btrim(family_name) <> '' and char_length(family_name) <= 100)),
  constraint profiles_locale_valid check (preferred_locale is null or preferred_locale ~ '^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$')
);
comment on table core.profiles is
  'One profile per Supabase Auth identity (id = auth.users.id). Created only by the trusted Auth trigger. Account status is written only by trusted functions.';

create table core.profile_contact_points (
  id uuid not null default gen_random_uuid(),
  profile_id uuid not null,
  kind text not null,
  value_normalized text not null,
  verified_at timestamptz,
  is_current boolean not null default true,
  superseded_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint profile_contact_points_pkey primary key (id),
  constraint profile_contact_points_profile_fkey foreign key (profile_id) references core.profiles (id) on delete restrict,
  constraint profile_contact_points_kind_valid check (kind in ('phone', 'email')),
  constraint profile_contact_points_value_format check (
    (kind = 'phone' and value_normalized ~ '^\+[1-9][0-9]{6,14}$')
    or (kind = 'email' and value_normalized ~ '^[^@[:space:]]+@[^@[:space:]]+$' and value_normalized = lower(value_normalized))),
  constraint profile_contact_points_current_state check ((is_current and superseded_at is null) or (not is_current and superseded_at is not null))
);
comment on table core.profile_contact_points is
  'Contact points mirrored from Supabase Auth by a trusted trigger; clients never write them. verified_at is copied from Auth confirmation timestamps. Normalized values only (no unkeyed hashes). Superseded rows are kept as history.';
-- A verified current value belongs to exactly one profile; a profile has at most one current value per kind.
create unique index profile_contact_points_verified_current_key
  on core.profile_contact_points (kind, value_normalized) where is_current and verified_at is not null;
create unique index profile_contact_points_current_per_kind_key
  on core.profile_contact_points (profile_id, kind) where is_current;
create index profile_contact_points_profile_idx on core.profile_contact_points (profile_id);

create table core.account_status_events (
  id uuid not null default gen_random_uuid(),
  profile_id uuid not null,
  previous_status text,
  new_status text not null,
  actor_id uuid,
  actor_kind text not null,
  reason text,
  request_id text,
  occurred_at timestamptz not null default now(),
  constraint account_status_events_pkey primary key (id),
  constraint account_status_events_profile_fkey foreign key (profile_id) references core.profiles (id) on delete restrict,
  constraint account_status_events_status_valid check (new_status in ('active', 'suspended') and (previous_status is null or previous_status in ('active', 'suspended'))),
  constraint account_status_events_actor_kind_valid check (actor_kind in ('staff', 'system', 'operator')),
  constraint account_status_events_staff_actor check (actor_kind <> 'staff' or actor_id is not null)
);
comment on table core.account_status_events is 'Append-only history of account status changes.';
create index account_status_events_profile_idx on core.account_status_events (profile_id, occurred_at);

-- ---------------------------------------------------------------------------
-- 3. Customer-facing role memberships (blueprint 2.2). Not an authorization source for internal staff.
-- ---------------------------------------------------------------------------
create table core.user_role_memberships (
  id uuid not null default gen_random_uuid(),
  profile_id uuid not null,
  role_id uuid not null,
  role_kind text not null default 'customer_facing',
  status text not null,
  valid_from timestamptz not null default now(),
  valid_until timestamptz,
  status_changed_by uuid,
  status_changed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint user_role_memberships_pkey primary key (id),
  constraint user_role_memberships_profile_fkey foreign key (profile_id) references core.profiles (id) on delete restrict,
  -- Composite FK: only customer-facing roles can appear here.
  constraint user_role_memberships_role_fkey foreign key (role_id, role_kind) references core.roles (id, kind) on delete restrict,
  constraint user_role_memberships_changed_by_fkey foreign key (status_changed_by) references core.profiles (id) on delete restrict,
  constraint user_role_memberships_role_kind_customer_facing check (role_kind = 'customer_facing'),
  constraint user_role_memberships_status_valid check (status in ('pending', 'approved', 'rejected', 'suspended', 'revoked')),
  constraint user_role_memberships_window_valid check (valid_until is null or valid_until > valid_from),
  constraint user_role_memberships_approved_has_time check (status <> 'approved' or status_changed_at is not null),
  constraint user_role_memberships_no_self_decision check (status_changed_by is null or status_changed_by <> profile_id)
);
comment on table core.user_role_memberships is
  'Customer, Rider and Motorcycle Owner memberships, independently approved. Only approved, current memberships on an active account carry authority. Written only by trusted functions.';
create unique index user_role_memberships_live_key
  on core.user_role_memberships (profile_id, role_id) where status in ('pending', 'approved', 'suspended');
create index user_role_memberships_role_idx on core.user_role_memberships (role_id);

create table core.role_selection_preferences (
  profile_id uuid not null,
  role_id uuid not null,
  role_kind text not null default 'customer_facing',
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint role_selection_preferences_pkey primary key (profile_id),
  constraint role_selection_preferences_profile_fkey foreign key (profile_id) references core.profiles (id) on delete restrict,
  constraint role_selection_preferences_role_fkey foreign key (role_id, role_kind) references core.roles (id, kind) on delete restrict,
  constraint role_selection_preferences_role_kind_customer_facing check (role_kind = 'customer_facing')
);
comment on table core.role_selection_preferences is
  'UI preference only (which customer-facing role the app shows). Never read by any authorization check.';

-- ---------------------------------------------------------------------------
-- 4. First-administrator bootstrap record, then internal staff memberships (blueprint 2.4)
-- ---------------------------------------------------------------------------
create table core.admin_bootstrap_records (
  id uuid not null default gen_random_uuid(),
  target_profile_id uuid not null,
  operator_identifier text not null,
  authorization_reference text not null,
  reason text not null,
  performed_by_db_role name not null default current_user,
  performed_by_session_user name not null default session_user,
  performed_at timestamptz not null default now(),
  constraint admin_bootstrap_records_pkey primary key (id),
  constraint admin_bootstrap_records_target_fkey foreign key (target_profile_id) references core.profiles (id) on delete restrict,
  constraint admin_bootstrap_records_operator_valid check (char_length(btrim(operator_identifier)) between 3 and 200),
  constraint admin_bootstrap_records_reference_valid check (char_length(btrim(authorization_reference)) between 3 and 200),
  constraint admin_bootstrap_records_reason_valid check (char_length(btrim(reason)) between 10 and 1000)
);
comment on table core.admin_bootstrap_records is
  'Immutable record of the single first-administrator bootstrap. The unique expression index below allows at most one row, ever.';
create unique index admin_bootstrap_records_single_key on core.admin_bootstrap_records ((true));

create table core.internal_staff_memberships (
  id uuid not null default gen_random_uuid(),
  profile_id uuid not null,
  role_id uuid not null,
  role_kind text not null default 'internal_staff',
  status text not null,
  scope_type text not null default 'platform',
  scope_ref uuid,
  valid_from timestamptz not null default now(),
  valid_until timestamptz,
  granted_by uuid,
  second_approver uuid,
  approved_at timestamptz,
  revoked_by uuid,
  revoked_at timestamptz,
  bootstrap_record_id uuid,
  reason text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  constraint internal_staff_memberships_pkey primary key (id),
  constraint internal_staff_memberships_profile_fkey foreign key (profile_id) references core.profiles (id) on delete restrict,
  constraint internal_staff_memberships_role_fkey foreign key (role_id, role_kind) references core.roles (id, kind) on delete restrict,
  constraint internal_staff_memberships_granted_by_fkey foreign key (granted_by) references core.profiles (id) on delete restrict,
  constraint internal_staff_memberships_second_approver_fkey foreign key (second_approver) references core.profiles (id) on delete restrict,
  constraint internal_staff_memberships_revoked_by_fkey foreign key (revoked_by) references core.profiles (id) on delete restrict,
  constraint internal_staff_memberships_bootstrap_fkey foreign key (bootstrap_record_id) references core.admin_bootstrap_records (id) on delete restrict,
  constraint internal_staff_memberships_role_kind_staff check (role_kind = 'internal_staff'),
  constraint internal_staff_memberships_status_valid check (status in ('pending_approval', 'active', 'revoked')),
  -- Fail-closed scope model: only the platform scope exists. A later migration that adds a scope type must
  -- also add its assignment evidence and a validated resolver in private.has_staff_permission; until then
  -- every non-platform scope is denied and cannot be stored.
  constraint internal_staff_memberships_scope_valid check (scope_type = 'platform' and scope_ref is null),
  constraint internal_staff_memberships_window_valid check (valid_until is null or valid_until > valid_from),
  constraint internal_staff_memberships_no_self_grant check (granted_by is null or granted_by <> profile_id),
  constraint internal_staff_memberships_approver_distinct check (
    second_approver is null or (second_approver <> profile_id and second_approver is distinct from granted_by)),
  constraint internal_staff_memberships_grantor_present check (granted_by is not null or bootstrap_record_id is not null),
  constraint internal_staff_memberships_active_approved check (status <> 'active' or approved_at is not null),
  constraint internal_staff_memberships_revocation_complete check (
    (status = 'revoked') = (revoked_at is not null and revoked_by is not null)),
  constraint internal_staff_memberships_reason_not_blank check (btrim(reason) <> '')
);
comment on table core.internal_staff_memberships is
  'Sole authorization source for Routely internal staff (Agent, Operations, Administrator). Written only by trusted functions. Pending, revoked, expired or out-of-scope rows grant nothing.';
create unique index internal_staff_memberships_live_key
  on core.internal_staff_memberships (profile_id, role_id) where status in ('pending_approval', 'active');
create index internal_staff_memberships_role_idx on core.internal_staff_memberships (role_id);

create table core.membership_authorization_events (
  id uuid not null default gen_random_uuid(),
  user_role_membership_id uuid,
  internal_staff_membership_id uuid,
  event_type text not null,
  from_status text,
  to_status text,
  actor_id uuid,
  actor_kind text not null,
  reason text,
  request_id text,
  occurred_at timestamptz not null default now(),
  constraint membership_authorization_events_pkey primary key (id),
  constraint membership_authorization_events_user_fkey foreign key (user_role_membership_id) references core.user_role_memberships (id) on delete restrict,
  constraint membership_authorization_events_staff_fkey foreign key (internal_staff_membership_id) references core.internal_staff_memberships (id) on delete restrict,
  -- Exactly one subject. Organization membership subjects are added by the organization migration.
  constraint membership_authorization_events_one_subject check (num_nonnulls(user_role_membership_id, internal_staff_membership_id) = 1),
  constraint membership_authorization_events_type_valid check (event_type in (
    'requested', 'granted', 'approved', 'rejected', 'suspended', 'reinstated', 'revoked', 'second_approved', 'bootstrap_granted')),
  constraint membership_authorization_events_actor_kind_valid check (actor_kind in ('user', 'staff', 'system', 'operator'))
);
comment on table core.membership_authorization_events is 'Append-only history of every membership state change.';
create index membership_authorization_events_user_idx on core.membership_authorization_events (user_role_membership_id) where user_role_membership_id is not null;
create index membership_authorization_events_staff_idx on core.membership_authorization_events (internal_staff_membership_id) where internal_staff_membership_id is not null;

-- ---------------------------------------------------------------------------
-- 5. Security audit (blueprint 2.11, architecture 11.2)
--    The local audit tables sit inside the database trust boundary: a database owner or superuser can
--    disable triggers or rewrite rows. Independent protection requires the audit exporter and a separately
--    administered write-only sink with WORM retention, which are NOT implemented here.
-- ---------------------------------------------------------------------------
create table audit.stream_cursors (
  stream text not null,
  last_seq bigint not null default 0,
  updated_at timestamptz not null default now(),
  constraint stream_cursors_pkey primary key (stream),
  constraint stream_cursors_last_seq_nonnegative check (last_seq >= 0)
);
comment on table audit.stream_cursors is
  'Per-stream gap-free sequence allocator: the row is locked by the UPDATE that allocates the next number, in the audited transaction. Only increments by exactly one.';
insert into audit.stream_cursors (stream) values ('security');

create table audit.audit_logs (
  id uuid not null default gen_random_uuid(),
  stream text not null default 'security',
  stream_seq bigint not null,
  occurred_at timestamptz not null default now(),
  actor_id uuid,
  actor_kind text not null,
  action text not null,
  resource_kind text not null,
  resource_id uuid,
  reason text,
  before_state jsonb,
  after_state jsonb,
  request_id text,
  constraint audit_logs_pkey primary key (id),
  constraint audit_logs_stream_seq_key unique (stream, stream_seq),
  constraint audit_logs_stream_fkey foreign key (stream) references audit.stream_cursors (stream) on delete restrict,
  constraint audit_logs_actor_kind_valid check (actor_kind in ('user', 'staff', 'system', 'operator')),
  constraint audit_logs_action_format check (action ~ '^[a-z][a-z_]*(\.[a-z_]+)+$'),
  constraint audit_logs_resource_kind_format check (resource_kind ~ '^[a-z][a-z_]*$'),
  constraint audit_logs_actor_present check (actor_kind in ('system', 'operator') or actor_id is not null),
  constraint audit_logs_state_objects check (
    (before_state is null or jsonb_typeof(before_state) = 'object') and (after_state is null or jsonb_typeof(after_state) = 'object'))
);
comment on table audit.audit_logs is
  'Append-only security audit log. resource_id is deliberately not a foreign key. Callers record identifiers and status values only: never passwords, OTPs, tokens or contact values.';
create index audit_logs_resource_idx on audit.audit_logs (resource_kind, resource_id, occurred_at);
create index audit_logs_actor_idx on audit.audit_logs (actor_id, occurred_at) where actor_id is not null;

create table audit.audit_export_outbox (
  id uuid not null default gen_random_uuid(),
  audit_log_id uuid not null,
  status text not null default 'pending',
  acknowledged_at timestamptz,
  created_at timestamptz not null default now(),
  constraint audit_export_outbox_pkey primary key (id),
  constraint audit_export_outbox_audit_log_key unique (audit_log_id),
  constraint audit_export_outbox_audit_log_fkey foreign key (audit_log_id) references audit.audit_logs (id) on delete restrict,
  constraint audit_export_outbox_status_valid check (status in ('pending', 'acknowledged')),
  constraint audit_export_outbox_ack_matches check ((status = 'acknowledged') = (acknowledged_at is not null))
);
comment on table audit.audit_export_outbox is
  'Security-audit export queue, distinct from ops.outbox_events. One row per audit row, written in the same transaction. No exporter exists yet: claiming, leases and sink acknowledgement are a later, separately administered component.';
create index audit_export_outbox_pending_idx on audit.audit_export_outbox (created_at) where status = 'pending';

-- ---------------------------------------------------------------------------
-- 6. Table triggers: updated_at, immutability, state-transition guards
-- ---------------------------------------------------------------------------
-- Guard functions are SECURITY INVOKER with an empty search_path and are never granted to anyone.
create function private.guard_role_permission_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.role_id is distinct from old.role_id or new.permission_id is distinct from old.permission_id
     or new.valid_from is distinct from old.valid_from or new.created_at is distinct from old.created_at
     or old.valid_until is not null then
    raise exception 'only valid_until may be set, once, on core.role_permissions' using errcode = 'restrict_violation';
  end if;
  return new;
end;
$$;

create function private.guard_contact_point_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if not old.is_current then
    raise exception 'superseded contact points are immutable' using errcode = 'restrict_violation';
  end if;
  if new.profile_id is distinct from old.profile_id or new.kind is distinct from old.kind
     or new.value_normalized is distinct from old.value_normalized or new.created_at is distinct from old.created_at then
    raise exception 'a contact point value is immutable; supersede it with a new row' using errcode = 'restrict_violation';
  end if;
  return new;
end;
$$;

create function private.guard_user_role_membership()
returns trigger language plpgsql set search_path = '' as $$
declare
  v_code text;
begin
  select r.code into v_code from core.roles r where r.id = new.role_id;
  if tg_op = 'INSERT' then
    if not (new.status = 'pending' or (new.status = 'approved' and v_code = 'customer')) then
      raise exception 'invalid initial membership status' using errcode = 'check_violation';
    end if;
  else
    if new.profile_id is distinct from old.profile_id or new.role_id is distinct from old.role_id
       or new.role_kind is distinct from old.role_kind or new.created_at is distinct from old.created_at then
      raise exception 'membership subject and role are immutable' using errcode = 'restrict_violation';
    end if;
    if new.status <> old.status and (old.status, new.status) not in (
         ('pending', 'approved'), ('pending', 'rejected'), ('pending', 'revoked'),
         ('approved', 'suspended'), ('approved', 'revoked'),
         ('suspended', 'approved'), ('suspended', 'revoked')) then
      raise exception 'membership transition % -> % is not permitted', old.status, new.status using errcode = 'restrict_violation';
    end if;
  end if;
  -- Rider and Owner approval always needs an identified decider other than the member.
  if new.status = 'approved' and v_code <> 'customer' and (new.status_changed_by is null or new.status_changed_by = new.profile_id) then
    raise exception 'approval of % requires a decider other than the member', v_code using errcode = 'check_violation';
  end if;
  return new;
end;
$$;

create function private.guard_staff_membership()
returns trigger language plpgsql set search_path = '' as $$
declare
  v_role core.roles%rowtype;
begin
  select * into v_role from core.roles r where r.id = new.role_id;
  -- Agent memberships are narrowing-only and need a validated scope type with assignment evidence,
  -- which does not exist yet. Fail closed until the Agent migration supplies it.
  if v_role.code = 'agent' then
    raise exception 'agent staff memberships are unavailable until a validated scope type exists' using errcode = 'feature_not_supported';
  end if;
  if tg_op = 'INSERT' then
    if new.status not in ('pending_approval', 'active') then
      raise exception 'invalid initial staff membership status' using errcode = 'check_violation';
    end if;
  else
    if new.profile_id is distinct from old.profile_id or new.role_id is distinct from old.role_id
       or new.role_kind is distinct from old.role_kind or new.scope_type is distinct from old.scope_type
       or new.scope_ref is distinct from old.scope_ref or new.granted_by is distinct from old.granted_by
       or new.bootstrap_record_id is distinct from old.bootstrap_record_id or new.created_at is distinct from old.created_at
       or new.valid_from is distinct from old.valid_from or new.reason is distinct from old.reason then
      raise exception 'staff membership subject, role, scope and grantor are immutable' using errcode = 'restrict_violation';
    end if;
    if new.status <> old.status and (old.status, new.status) not in (
         ('pending_approval', 'active'), ('pending_approval', 'revoked'), ('active', 'revoked')) then
      raise exception 'staff membership transition % -> % is not permitted', old.status, new.status using errcode = 'restrict_violation';
    end if;
  end if;
  if new.bootstrap_record_id is not null and v_role.code <> 'administrator' then
    raise exception 'bootstrap may only create an administrator membership' using errcode = 'check_violation';
  end if;
  if new.status = 'active' and v_role.requires_second_approval
     and new.second_approver is null and new.bootstrap_record_id is null then
    raise exception 'role % requires a second approver', v_role.code using errcode = 'check_violation';
  end if;
  return new;
end;
$$;

create function private.guard_audit_export_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.audit_log_id is distinct from old.audit_log_id or new.created_at is distinct from old.created_at
     or not (old.status = 'pending' and new.status = 'acknowledged') then
    raise exception 'audit export rows may only move from pending to acknowledged' using errcode = 'restrict_violation';
  end if;
  return new;
end;
$$;

create function private.guard_stream_cursor_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.stream is distinct from old.stream or new.last_seq <> old.last_seq + 1 then
    raise exception 'an audit stream cursor only advances by exactly one' using errcode = 'restrict_violation';
  end if;
  return new;
end;
$$;

-- updated_at on mutable tables
create trigger roles_set_updated_at before update on core.roles for each row execute function private.set_updated_at();
create trigger permissions_set_updated_at before update on core.permissions for each row execute function private.set_updated_at();
create trigger retention_classes_set_updated_at before update on audit.retention_classes for each row execute function private.set_updated_at();
create trigger profiles_set_updated_at before update on core.profiles for each row execute function private.set_updated_at();
create trigger profile_contact_points_set_updated_at before update on core.profile_contact_points for each row execute function private.set_updated_at();
create trigger user_role_memberships_set_updated_at before update on core.user_role_memberships for each row execute function private.set_updated_at();
create trigger role_selection_preferences_set_updated_at before update on core.role_selection_preferences for each row execute function private.set_updated_at();
create trigger internal_staff_memberships_set_updated_at before update on core.internal_staff_memberships for each row execute function private.set_updated_at();

-- Never deleted or truncated: catalogues, identity, memberships, history.
do $reject_triggers$
declare
  t text;
begin
  foreach t in array array[
    'core.roles', 'core.permissions', 'core.role_permissions', 'audit.retention_classes', 'core.profiles',
    'core.profile_contact_points', 'core.account_status_events', 'core.user_role_memberships',
    'core.role_selection_preferences', 'core.admin_bootstrap_records', 'core.internal_staff_memberships',
    'core.membership_authorization_events', 'audit.stream_cursors', 'audit.audit_logs', 'audit.audit_export_outbox']
  loop
    execute format('create trigger %I before delete on %s for each row execute function private.reject_mutation()',
                   replace(split_part(t, '.', 2), '.', '_') || '_reject_delete', t);
    execute format('create trigger %I before truncate on %s for each statement execute function private.reject_mutation()',
                   replace(split_part(t, '.', 2), '.', '_') || '_reject_truncate', t);
  end loop;
  -- Fully immutable (append-only or one-shot) tables also reject UPDATE.
  foreach t in array array[
    'core.account_status_events', 'core.admin_bootstrap_records', 'core.membership_authorization_events', 'audit.audit_logs']
  loop
    execute format('create trigger %I before update on %s for each row execute function private.reject_mutation()',
                   split_part(t, '.', 2) || '_reject_update', t);
  end loop;
end
$reject_triggers$;

create trigger roles_reject_identity_change before update of code, kind on core.roles
  for each row execute function private.reject_mutation();
create trigger permissions_reject_identity_change before update of code on core.permissions
  for each row execute function private.reject_mutation();
create trigger profiles_reject_identity_change before update of id on core.profiles
  for each row execute function private.reject_mutation();
create trigger role_permissions_guard_update before update on core.role_permissions
  for each row execute function private.guard_role_permission_update();
create trigger profile_contact_points_guard_update before update on core.profile_contact_points
  for each row execute function private.guard_contact_point_update();
create trigger user_role_memberships_guard before insert or update on core.user_role_memberships
  for each row execute function private.guard_user_role_membership();
create trigger internal_staff_memberships_guard before insert or update on core.internal_staff_memberships
  for each row execute function private.guard_staff_membership();
create trigger audit_export_outbox_guard_update before update on audit.audit_export_outbox
  for each row execute function private.guard_audit_export_update();
create trigger stream_cursors_guard_update before update on audit.stream_cursors
  for each row execute function private.guard_stream_cursor_update();

-- ---------------------------------------------------------------------------
-- 7. Row level security: enabled and forced, no policies (default deny), no grants.
-- ---------------------------------------------------------------------------
do $rls$
declare
  t text;
begin
  foreach t in array array[
    'core.roles', 'core.permissions', 'core.role_permissions', 'audit.retention_classes', 'core.profiles',
    'core.profile_contact_points', 'core.account_status_events', 'core.user_role_memberships',
    'core.role_selection_preferences', 'core.admin_bootstrap_records', 'core.internal_staff_memberships',
    'core.membership_authorization_events', 'audit.stream_cursors', 'audit.audit_logs', 'audit.audit_export_outbox']
  loop
    execute format('alter table %s enable row level security', t);
    execute format('alter table %s force row level security', t);
  end loop;
end
$rls$;

-- ---------------------------------------------------------------------------
-- 8. Seed catalogue (PROVISIONAL, minimal, least privilege)
--    Customer-facing roles: customer, rider, motorcycle_owner.
--    Staff roles: agent (no permissions, cannot yet hold a membership), operations (no permissions yet),
--    administrator (second approval required for any further administrator).
--    Only the administrator receives permissions, and only the six below.
-- ---------------------------------------------------------------------------
insert into core.roles (code, kind, display_name, requires_second_approval) values
  ('customer', 'customer_facing', 'Customer', false),
  ('rider', 'customer_facing', 'Rider', false),
  ('motorcycle_owner', 'customer_facing', 'Motorcycle owner', false),
  ('agent', 'internal_staff', 'Agent', false),
  ('operations', 'internal_staff', 'Operations', false),
  ('administrator', 'internal_staff', 'Administrator', true);

insert into core.permissions (code, domain, description, is_sensitive, is_high_privilege, is_delegable) values
  ('staff.membership.grant', 'authorization', 'Grant or second-approve internal staff memberships', true, true, true),
  ('staff.membership.revoke', 'authorization', 'Revoke internal staff memberships', true, true, true),
  ('role_membership.decide', 'authorization', 'Approve or reject Rider and Motorcycle Owner membership requests', true, true, true),
  ('role_membership.restrict', 'authorization', 'Suspend, reinstate or revoke customer-facing role memberships', true, false, true),
  ('account.status.change', 'identity', 'Suspend or reinstate an account', true, true, true),
  ('profile.read_sensitive', 'identity', 'Read a profile with contact points (purpose-limited and audited)', true, false, true);

insert into core.role_permissions (role_id, permission_id)
select r.id, p.id from core.roles r cross join core.permissions p where r.code = 'administrator';

-- ---------------------------------------------------------------------------
-- 9. Private helpers (SECURITY INVOKER unless stated; empty search_path; never granted to any role).
--    They run as the migration owner when called from the definer commands below.
-- ---------------------------------------------------------------------------
create function private.request_id()
returns text language plpgsql stable set search_path = '' as $$
begin
  return left(nullif(btrim(nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-request-id'), ''), 128);
exception when others then
  return null;
end;
$$;

create function private.write_audit(
  p_actor_id uuid, p_actor_kind text, p_action text, p_resource_kind text, p_resource_id uuid,
  p_reason text, p_before jsonb, p_after jsonb)
returns uuid language plpgsql set search_path = '' as $$
declare
  v_seq bigint;
  v_id uuid;
begin
  -- Locks the cursor row until the surrounding transaction ends: audit rows are numbered without gaps.
  update audit.stream_cursors set last_seq = last_seq + 1, updated_at = now()
   where stream = 'security' returning last_seq into v_seq;
  if v_seq is null then
    raise exception 'audit stream cursor is missing' using errcode = 'object_not_in_prerequisite_state';
  end if;
  insert into audit.audit_logs (stream, stream_seq, actor_id, actor_kind, action, resource_kind, resource_id,
                                reason, before_state, after_state, request_id)
  values ('security', v_seq, p_actor_id, p_actor_kind, p_action, p_resource_kind, p_resource_id,
          p_reason, p_before, p_after, private.request_id())
  returning id into v_id;
  insert into audit.audit_export_outbox (audit_log_id) values (v_id);
  return v_id;
end;
$$;

create function private.record_membership_event(
  p_user_membership uuid, p_staff_membership uuid, p_event_type text, p_from text, p_to text,
  p_actor uuid, p_actor_kind text, p_reason text)
returns void language plpgsql set search_path = '' as $$
begin
  insert into core.membership_authorization_events (user_role_membership_id, internal_staff_membership_id,
    event_type, from_status, to_status, actor_id, actor_kind, reason, request_id)
  values (p_user_membership, p_staff_membership, p_event_type, p_from, p_to, p_actor, p_actor_kind, p_reason,
          private.request_id());
end;
$$;

create function private.has_verified_contact(p_profile_id uuid)
returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from core.profile_contact_points c
                  where c.profile_id = p_profile_id and c.is_current and c.verified_at is not null)
$$;

-- Live-state authorization check for internal staff. Ignores JWT claims, user metadata, Agent profiles and
-- role selection. Every condition must hold now: active account, a verified contact, an active unexpired
-- membership, an active role, a current role-permission mapping and a recognised scope. Any scope other than
-- the platform scope is denied because no scope resolver exists yet (fail closed).
create function private.has_staff_permission(
  p_profile_id uuid, p_permission_code text, p_scope_type text default 'platform', p_scope_ref uuid default null)
returns boolean language sql stable set search_path = '' as $$
  select coalesce(
    p_profile_id is not null
    and p_scope_type = 'platform' and p_scope_ref is null
    and exists (
      select 1
        from core.profiles pr
        join core.internal_staff_memberships m on m.profile_id = pr.id
        join core.roles r on r.id = m.role_id
        join core.role_permissions rp on rp.role_id = r.id
        join core.permissions pm on pm.id = rp.permission_id
       where pr.id = p_profile_id
         and pr.account_status = 'active'
         and m.status = 'active'
         and m.scope_type = 'platform' and m.scope_ref is null
         and m.valid_from <= now() and (m.valid_until is null or m.valid_until > now())
         and r.is_active
         and rp.valid_from <= now() and (rp.valid_until is null or rp.valid_until > now())
         and pm.code = p_permission_code
         and private.has_verified_contact(pr.id)),
    false)
$$;

create function private.has_role_membership(p_profile_id uuid, p_role_code text)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1
      from core.profiles pr
      join core.user_role_memberships m on m.profile_id = pr.id
      join core.roles r on r.id = m.role_id
     where pr.id = p_profile_id and pr.account_status = 'active'
       and m.status = 'approved'
       and m.valid_from <= now() and (m.valid_until is null or m.valid_until > now())
       and r.is_active and r.code = p_role_code)
$$;

create function private.count_other_valid_administrators(p_excluding uuid)
returns integer language sql stable set search_path = '' as $$
  select count(*)::integer
    from core.internal_staff_memberships m
    join core.roles r on r.id = m.role_id
    join core.profiles p on p.id = m.profile_id
   where r.code = 'administrator' and m.status = 'active' and m.profile_id <> p_excluding
     and p.account_status = 'active'
     and m.valid_from <= now() and (m.valid_until is null or m.valid_until > now())
$$;

create function private.require_actor(p_require_active boolean)
returns uuid language plpgsql stable set search_path = '' as $$
declare
  v_actor uuid;
  v_status text;
begin
  v_actor := auth.uid();
  if v_actor is null then
    raise exception 'authentication required' using errcode = 'invalid_authorization_specification';
  end if;
  select p.account_status into v_status from core.profiles p where p.id = v_actor;
  if v_status is null or (p_require_active and v_status <> 'active') then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  return v_actor;
end;
$$;

create function private.require_staff_permission(p_actor uuid, p_permission_code text)
returns void language plpgsql stable set search_path = '' as $$
begin
  if not private.has_staff_permission(p_actor, p_permission_code) then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
end;
$$;

-- Delegation: the grantor may only pass on permissions that are delegable AND that the grantor holds now.
create function private.require_delegable(p_actor uuid, p_role_id uuid)
returns void language plpgsql stable set search_path = '' as $$
begin
  if exists (
    select 1
      from core.role_permissions rp
      join core.permissions pm on pm.id = rp.permission_id
     where rp.role_id = p_role_id
       and rp.valid_from <= now() and (rp.valid_until is null or rp.valid_until > now())
       and not (pm.is_delegable and private.has_staff_permission(p_actor, pm.code))) then
    raise exception 'delegation exceeds the grantor authority' using errcode = 'insufficient_privilege';
  end if;
end;
$$;

create function private.require_reason(p_reason text)
returns text language plpgsql immutable set search_path = '' as $$
begin
  if p_reason is null or char_length(btrim(p_reason)) < 3 or char_length(p_reason) > 1000 then
    raise exception 'a reason of 3 to 1000 characters is required' using errcode = 'invalid_parameter_value';
  end if;
  return btrim(p_reason);
end;
$$;

-- Contact synchronisation. Normalisation: phone = '+' and digits (E.164 shape), email = lower-cased trimmed.
-- A value that fails normalisation is treated as absent (it never becomes a verified contact) and a warning
-- without the value is raised; this keeps Auth sign-up available while failing closed on verification.
-- A value that differs from the current one is mirrored as verified only when Auth's confirmation timestamp
-- changed in the same write (p_fresh). An Auth admin edit that changes the value while leaving an old
-- confirmation timestamp in place must not carry that old verification over to the new value.
create function private.sync_contact_point(
  p_profile_id uuid, p_kind text, p_raw text, p_confirmed_at timestamptz, p_fresh boolean)
returns void language plpgsql set search_path = '' as $$
declare
  v_value text;
  v_cur core.profile_contact_points%rowtype;
  v_id uuid;
  v_verified timestamptz := case when p_fresh then p_confirmed_at end;
begin
  if p_kind = 'phone' then
    v_value := nullif(regexp_replace(coalesce(p_raw, ''), '[^0-9]', '', 'g'), '');
    if v_value is not null then v_value := '+' || v_value; end if;
    if v_value is not null and v_value !~ '^\+[1-9][0-9]{6,14}$' then v_value := null; end if;
  else
    v_value := nullif(lower(btrim(coalesce(p_raw, ''))), '');
    if v_value is not null and v_value !~ '^[^@[:space:]]+@[^@[:space:]]+$' then v_value := null; end if;
  end if;
  if p_raw is not null and btrim(p_raw) <> '' and v_value is null then
    raise warning 'routely: an Auth % could not be normalised and was not mirrored', p_kind;
  end if;

  select * into v_cur from core.profile_contact_points
   where profile_id = p_profile_id and kind = p_kind and is_current for update;

  if v_value is null then
    if found then
      update core.profile_contact_points set is_current = false, superseded_at = now() where id = v_cur.id;
      perform private.write_audit(null, 'system', 'contact_point.removed', 'profile_contact_point', v_cur.id, null,
        jsonb_build_object('kind', p_kind, 'verified', v_cur.verified_at is not null), null);
    end if;
    return;
  end if;

  if found and v_cur.value_normalized = v_value then
    if v_cur.verified_at is distinct from p_confirmed_at then
      update core.profile_contact_points set verified_at = p_confirmed_at where id = v_cur.id;
      perform private.write_audit(null, 'system', 'contact_point.verification_changed', 'profile_contact_point', v_cur.id, null,
        jsonb_build_object('kind', p_kind, 'verified', v_cur.verified_at is not null),
        jsonb_build_object('kind', p_kind, 'verified', p_confirmed_at is not null));
    end if;
    return;
  end if;

  if found then
    update core.profile_contact_points set is_current = false, superseded_at = now() where id = v_cur.id;
  end if;
  insert into core.profile_contact_points (profile_id, kind, value_normalized, verified_at)
  values (p_profile_id, p_kind, v_value, v_verified) returning id into v_id;
  perform private.write_audit(null, 'system', case when v_cur.id is null then 'contact_point.added' else 'contact_point.replaced' end,
    'profile_contact_point', v_id, null,
    case when v_cur.id is null then null else jsonb_build_object('kind', p_kind, 'contact_point_id', v_cur.id) end,
    jsonb_build_object('kind', p_kind, 'verified', v_verified is not null));
end;
$$;

-- Trusted Auth trigger function (SECURITY DEFINER: Auth's role has no access to Routely schemas).
-- Creates the profile and the basic Customer membership (never Rider, Owner or staff) and mirrors contact
-- verification state. Anonymous Auth users get no profile until they become permanent identities.
-- A failure here aborts the Auth write (fail closed).
create function private.sync_auth_identity()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_customer uuid;
  v_membership uuid;
  v_rows integer;
  v_phone_fresh boolean;
  v_email_fresh boolean;
begin
  if coalesce(new.is_anonymous, false) then
    return null;
  end if;

  insert into core.profiles (id) values (new.id) on conflict (id) do nothing;
  get diagnostics v_rows = row_count;
  if v_rows = 1 then
    select r.id into v_customer from core.roles r where r.code = 'customer' and r.kind = 'customer_facing';
    if v_customer is null then
      raise exception 'customer role is missing' using errcode = 'object_not_in_prerequisite_state';
    end if;
    insert into core.user_role_memberships (profile_id, role_id, status, status_changed_at)
    values (new.id, v_customer, 'approved', now()) returning id into v_membership;
    insert into core.account_status_events (profile_id, previous_status, new_status, actor_kind, reason, request_id)
    values (new.id, null, 'active', 'system', 'signup', private.request_id());
    perform private.record_membership_event(v_membership, null, 'granted', null, 'approved', null, 'system', 'signup');
    perform private.write_audit(null, 'system', 'profile.created', 'profile', new.id, 'signup', null,
      jsonb_build_object('account_status', 'active'));
    perform private.write_audit(null, 'system', 'role_membership.granted', 'user_role_membership', v_membership, 'signup', null,
      jsonb_build_object('role', 'customer', 'status', 'approved'));
  end if;

  if tg_op = 'INSERT' then
    v_phone_fresh := true;
    v_email_fresh := true;
  else
    v_phone_fresh := new.phone_confirmed_at is distinct from old.phone_confirmed_at;
    v_email_fresh := new.email_confirmed_at is distinct from old.email_confirmed_at;
  end if;
  perform private.sync_contact_point(new.id, 'phone', new.phone, new.phone_confirmed_at, v_phone_fresh);
  perform private.sync_contact_point(new.id, 'email', new.email, new.email_confirmed_at, v_email_fresh);
  return null;
end;
$$;

-- First administrator (operator procedure, docs/security/first-administrator-bootstrap.md).
-- SECURITY INVOKER on purpose: it only runs for the schema owner (checked against current_user) and is
-- granted to nobody. The operator identifier and authorization reference are caller-ASSERTED text and are
-- NOT verified identity; only session_user/current_user are database-established, and they identify a
-- database role, not a person. Human authorization is an external controlled procedure. The function can
-- succeed exactly once, ever, and fails closed for every other caller.
create function private.bootstrap_first_administrator(
  p_target_profile_id uuid, p_operator_identifier text, p_authorization_reference text, p_reason text)
returns uuid language plpgsql set search_path = '' as $$
declare
  v_owner name;
  v_role uuid;
  v_record uuid;
  v_membership uuid;
begin
  select pg_catalog.pg_get_userbyid(n.nspowner) into v_owner from pg_catalog.pg_namespace n where n.nspname = 'core';
  if current_user <> v_owner then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  if exists (select 1 from core.admin_bootstrap_records) then
    raise exception 'first-administrator bootstrap has already been performed and cannot run again'
      using errcode = 'object_not_in_prerequisite_state';
  end if;
  if exists (select 1 from core.internal_staff_memberships m join core.roles r on r.id = m.role_id where r.code = 'administrator') then
    raise exception 'an administrator membership already exists or has existed; bootstrap is not applicable'
      using errcode = 'object_not_in_prerequisite_state';
  end if;
  if not exists (select 1 from core.profiles p where p.id = p_target_profile_id and p.account_status = 'active')
     or not private.has_verified_contact(p_target_profile_id) then
    raise exception 'the target must be an active profile with a verified contact point'
      using errcode = 'invalid_parameter_value';
  end if;

  select r.id into v_role from core.roles r where r.code = 'administrator' and r.kind = 'internal_staff';
  insert into core.admin_bootstrap_records (target_profile_id, operator_identifier, authorization_reference, reason)
  values (p_target_profile_id, btrim(p_operator_identifier), btrim(p_authorization_reference), btrim(p_reason))
  returning id into v_record;
  insert into core.internal_staff_memberships (profile_id, role_id, status, approved_at, bootstrap_record_id, reason)
  values (p_target_profile_id, v_role, 'active', now(), v_record, 'first administrator bootstrap')
  returning id into v_membership;
  perform private.record_membership_event(null, v_membership, 'bootstrap_granted', null, 'active', null, 'operator', 'first administrator bootstrap');
  perform private.write_audit(null, 'operator', 'staff_membership.bootstrap', 'internal_staff_membership', v_membership,
    btrim(p_reason), null,
    jsonb_build_object('profile_id', p_target_profile_id, 'role', 'administrator', 'bootstrap_record_id', v_record,
                       'asserted_operator_unverified', btrim(p_operator_identifier),
                       'authorization_reference_unverified', btrim(p_authorization_reference),
                       'database_session_user', session_user::text, 'database_current_user', current_user::text));
  return v_membership;
end;
$$;

-- ---------------------------------------------------------------------------
-- 10. Auth triggers. auth.users is Supabase-managed: M002 only adds these two triggers (no other change).
-- ---------------------------------------------------------------------------
create trigger routely_auth_user_created
  after insert on auth.users
  for each row execute function private.sync_auth_identity();
create trigger routely_auth_user_identity_changed
  after update of email, phone, email_confirmed_at, phone_confirmed_at, is_anonymous on auth.users
  for each row
  when (old.email is distinct from new.email or old.phone is distinct from new.phone
        or old.email_confirmed_at is distinct from new.email_confirmed_at
        or old.phone_confirmed_at is distinct from new.phone_confirmed_at
        or old.is_anonymous is distinct from new.is_anonymous)
  execute function private.sync_auth_identity();

-- ---------------------------------------------------------------------------
-- 11. Client commands and narrow reads (public schema, SECURITY DEFINER, empty search_path).
--     Each re-derives the caller from auth.uid(), checks live state, writes events and audit rows in the
--     same transaction, and is granted to `authenticated` only (section 13).
-- ---------------------------------------------------------------------------
create function public.get_my_profile()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(false);
begin
  return (select jsonb_build_object(
            'id', p.id, 'display_name', p.display_name, 'given_name', p.given_name, 'family_name', p.family_name,
            'preferred_locale', p.preferred_locale, 'account_status', p.account_status,
            'onboarding_status', p.onboarding_status,
            'contact_points', coalesce((
              select jsonb_agg(jsonb_build_object('kind', c.kind, 'value', c.value_normalized,
                                                  'verified', c.verified_at is not null, 'verified_at', c.verified_at)
                               order by c.kind)
                from core.profile_contact_points c where c.profile_id = p.id and c.is_current), '[]'::jsonb))
            from core.profiles p where p.id = v_actor);
end;
$$;

create function public.update_my_profile(
  p_display_name text default null, p_given_name text default null, p_family_name text default null,
  p_preferred_locale text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_fields text[] := array[]::text[];
begin
  if p_display_name is not null then v_fields := array_append(v_fields, 'display_name'); end if;
  if p_given_name is not null then v_fields := array_append(v_fields, 'given_name'); end if;
  if p_family_name is not null then v_fields := array_append(v_fields, 'family_name'); end if;
  if p_preferred_locale is not null then v_fields := array_append(v_fields, 'preferred_locale'); end if;
  if cardinality(v_fields) = 0 then
    return;
  end if;
  update core.profiles set
    display_name = coalesce(btrim(p_display_name), display_name),
    given_name = coalesce(btrim(p_given_name), given_name),
    family_name = coalesce(btrim(p_family_name), family_name),
    preferred_locale = coalesce(btrim(p_preferred_locale), preferred_locale)
   where id = v_actor;
  perform private.write_audit(v_actor, 'user', 'profile.updated', 'profile', v_actor, null, null,
    jsonb_build_object('fields', to_jsonb(v_fields)));
end;
$$;

-- Informational only (UI): the server re-checks live state for every protected operation.
create function public.get_my_access()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(false);
  v_active boolean;
begin
  select p.account_status = 'active' into v_active from core.profiles p where p.id = v_actor;
  return jsonb_build_object(
    'profile_id', v_actor,
    'account_active', v_active,
    'customer_facing_roles', case when v_active then coalesce((
        select jsonb_agg(r.code order by r.code)
          from core.user_role_memberships m join core.roles r on r.id = m.role_id
         where m.profile_id = v_actor and m.status = 'approved' and r.is_active
           and m.valid_from <= now() and (m.valid_until is null or m.valid_until > now())), '[]'::jsonb)
      else '[]'::jsonb end,
    'pending_roles', coalesce((
        select jsonb_agg(r.code order by r.code)
          from core.user_role_memberships m join core.roles r on r.id = m.role_id
         where m.profile_id = v_actor and m.status = 'pending'), '[]'::jsonb),
    'staff_roles', case when v_active then coalesce((
        select jsonb_agg(r.code order by r.code)
          from core.internal_staff_memberships m join core.roles r on r.id = m.role_id
         where m.profile_id = v_actor and m.status = 'active' and r.is_active
           and m.valid_from <= now() and (m.valid_until is null or m.valid_until > now())), '[]'::jsonb)
      else '[]'::jsonb end);
end;
$$;

create function public.set_my_role_preference(p_role_code text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_role uuid;
begin
  select r.id into v_role from core.roles r where r.code = p_role_code and r.kind = 'customer_facing' and r.is_active;
  if v_role is null then
    raise exception 'unknown role' using errcode = 'invalid_parameter_value';
  end if;
  -- Sanity for the UI only; the preference itself never grants or affects authority.
  if not private.has_role_membership(v_actor, p_role_code) then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  insert into core.role_selection_preferences (profile_id, role_id) values (v_actor, v_role)
  on conflict (profile_id) do update set role_id = excluded.role_id;
end;
$$;

create function public.request_role_membership(p_role_code text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_role uuid;
  v_id uuid;
begin
  -- Customer membership is created by the trusted signup process, never requested here.
  select r.id into v_role from core.roles r
   where r.code = p_role_code and r.kind = 'customer_facing' and r.is_active and r.code <> 'customer';
  if v_role is null then
    raise exception 'unknown or non-requestable role' using errcode = 'invalid_parameter_value';
  end if;
  insert into core.user_role_memberships (profile_id, role_id, status) values (v_actor, v_role, 'pending')
  returning id into v_id;
  perform private.record_membership_event(v_id, null, 'requested', null, 'pending', v_actor, 'user', null);
  perform private.write_audit(v_actor, 'user', 'role_membership.requested', 'user_role_membership', v_id, null, null,
    jsonb_build_object('role', p_role_code, 'status', 'pending'));
  return v_id;
end;
$$;

create function public.staff_decide_role_membership(p_membership_id uuid, p_decision text, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_m core.user_role_memberships%rowtype;
  v_new text;
begin
  perform private.require_staff_permission(v_actor, 'role_membership.decide');
  if p_decision not in ('approve', 'reject') then
    raise exception 'decision must be approve or reject' using errcode = 'invalid_parameter_value';
  end if;
  select * into v_m from core.user_role_memberships where id = p_membership_id for update;
  if not found then
    raise exception 'membership not found' using errcode = 'no_data_found';
  end if;
  if v_m.profile_id = v_actor then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  if v_m.status <> 'pending' then
    raise exception 'membership is not pending' using errcode = 'object_not_in_prerequisite_state';
  end if;
  v_new := case p_decision when 'approve' then 'approved' else 'rejected' end;
  if v_new = 'approved' and not exists (select 1 from core.profiles p where p.id = v_m.profile_id and p.account_status = 'active') then
    raise exception 'the member account is not active' using errcode = 'object_not_in_prerequisite_state';
  end if;
  update core.user_role_memberships set status = v_new, status_changed_by = v_actor, status_changed_at = now()
   where id = v_m.id;
  perform private.record_membership_event(v_m.id, null, v_new, 'pending', v_new, v_actor, 'staff', v_reason);
  perform private.write_audit(v_actor, 'staff', 'role_membership.' || v_new, 'user_role_membership', v_m.id, v_reason,
    jsonb_build_object('status', 'pending'), jsonb_build_object('status', v_new, 'profile_id', v_m.profile_id));
end;
$$;

create function public.staff_restrict_role_membership(p_membership_id uuid, p_action text, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_m core.user_role_memberships%rowtype;
  v_new text;
  v_event text;
begin
  perform private.require_staff_permission(v_actor, 'role_membership.restrict');
  if p_action not in ('suspend', 'reinstate', 'revoke') then
    raise exception 'action must be suspend, reinstate or revoke' using errcode = 'invalid_parameter_value';
  end if;
  select * into v_m from core.user_role_memberships where id = p_membership_id for update;
  if not found then
    raise exception 'membership not found' using errcode = 'no_data_found';
  end if;
  if v_m.profile_id = v_actor then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  v_new := case p_action when 'suspend' then 'suspended' when 'reinstate' then 'approved' else 'revoked' end;
  v_event := case p_action when 'suspend' then 'suspended' when 'reinstate' then 'reinstated' else 'revoked' end;
  if (v_m.status, v_new) not in (('approved', 'suspended'), ('suspended', 'approved'),
                                 ('pending', 'revoked'), ('approved', 'revoked'), ('suspended', 'revoked')) then
    raise exception 'membership transition is not permitted' using errcode = 'object_not_in_prerequisite_state';
  end if;
  if v_new = 'approved' and not exists (select 1 from core.profiles p where p.id = v_m.profile_id and p.account_status = 'active') then
    raise exception 'the member account is not active' using errcode = 'object_not_in_prerequisite_state';
  end if;
  update core.user_role_memberships set status = v_new, status_changed_by = v_actor, status_changed_at = now()
   where id = v_m.id;
  perform private.record_membership_event(v_m.id, null, v_event, v_m.status, v_new, v_actor, 'staff', v_reason);
  perform private.write_audit(v_actor, 'staff', 'role_membership.' || v_event, 'user_role_membership', v_m.id, v_reason,
    jsonb_build_object('status', v_m.status), jsonb_build_object('status', v_new, 'profile_id', v_m.profile_id));
end;
$$;

create function public.staff_set_account_status(p_profile_id uuid, p_new_status text, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_old text;
begin
  perform private.require_staff_permission(v_actor, 'account.status.change');
  if p_new_status not in ('active', 'suspended') then
    raise exception 'status must be active or suspended' using errcode = 'invalid_parameter_value';
  end if;
  if p_profile_id = v_actor then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(7230000001);
  select p.account_status into v_old from core.profiles p where p.id = p_profile_id for update;
  if v_old is null then
    raise exception 'profile not found' using errcode = 'no_data_found';
  end if;
  if v_old = p_new_status then
    raise exception 'account already has that status' using errcode = 'object_not_in_prerequisite_state';
  end if;
  -- Never lock out the last valid administrator (there is no break-glass path).
  if p_new_status = 'suspended'
     and exists (select 1 from core.internal_staff_memberships m join core.roles r on r.id = m.role_id
                  where r.code = 'administrator' and m.status = 'active' and m.profile_id = p_profile_id)
     and private.count_other_valid_administrators(p_profile_id) = 0 then
    raise exception 'the last valid administrator cannot be suspended' using errcode = 'object_not_in_prerequisite_state';
  end if;
  update core.profiles set account_status = p_new_status where id = p_profile_id;
  insert into core.account_status_events (profile_id, previous_status, new_status, actor_id, actor_kind, reason, request_id)
  values (p_profile_id, v_old, p_new_status, v_actor, 'staff', v_reason, private.request_id());
  perform private.write_audit(v_actor, 'staff', 'account.status_changed', 'profile', p_profile_id, v_reason,
    jsonb_build_object('account_status', v_old), jsonb_build_object('account_status', p_new_status));
end;
$$;

create function public.staff_grant_membership(
  p_profile_id uuid, p_role_code text, p_reason text, p_valid_until timestamptz default null)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_role core.roles%rowtype;
  v_status text;
  v_id uuid;
begin
  perform private.require_staff_permission(v_actor, 'staff.membership.grant');
  if p_profile_id = v_actor then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  select * into v_role from core.roles r where r.code = p_role_code and r.kind = 'internal_staff' and r.is_active;
  if not found then
    raise exception 'unknown or inactive staff role' using errcode = 'invalid_parameter_value';
  end if;
  if not exists (select 1 from core.profiles p where p.id = p_profile_id and p.account_status = 'active') then
    raise exception 'the target account does not exist or is not active' using errcode = 'invalid_parameter_value';
  end if;
  perform private.require_delegable(v_actor, v_role.id);
  v_status := case when v_role.requires_second_approval then 'pending_approval' else 'active' end;
  insert into core.internal_staff_memberships (profile_id, role_id, status, valid_until, granted_by, approved_at, reason)
  values (p_profile_id, v_role.id, v_status, p_valid_until, v_actor,
          case when v_status = 'active' then now() end, v_reason)
  returning id into v_id;
  perform private.record_membership_event(null, v_id, 'granted', null, v_status, v_actor, 'staff', v_reason);
  perform private.write_audit(v_actor, 'staff', 'staff_membership.granted', 'internal_staff_membership', v_id, v_reason, null,
    jsonb_build_object('profile_id', p_profile_id, 'role', p_role_code, 'status', v_status));
  return v_id;
end;
$$;

-- Second approval: a different person who holds the grant permission themselves, never the grantor
-- or the grantee, and who is within the delegation limits for that role.
create function public.staff_approve_membership(p_membership_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_m core.internal_staff_memberships%rowtype;
begin
  perform private.require_staff_permission(v_actor, 'staff.membership.grant');
  select * into v_m from core.internal_staff_memberships where id = p_membership_id for update;
  if not found then
    raise exception 'membership not found' using errcode = 'no_data_found';
  end if;
  if v_m.profile_id = v_actor or v_m.granted_by is not distinct from v_actor then
    raise exception 'permission denied' using errcode = 'insufficient_privilege';
  end if;
  if v_m.status <> 'pending_approval' then
    raise exception 'membership is not awaiting approval' using errcode = 'object_not_in_prerequisite_state';
  end if;
  if not exists (select 1 from core.profiles p where p.id = v_m.profile_id and p.account_status = 'active') then
    raise exception 'the target account is not active' using errcode = 'object_not_in_prerequisite_state';
  end if;
  perform private.require_delegable(v_actor, v_m.role_id);
  update core.internal_staff_memberships set status = 'active', second_approver = v_actor, approved_at = now()
   where id = v_m.id;
  perform private.record_membership_event(null, v_m.id, 'second_approved', 'pending_approval', 'active', v_actor, 'staff', v_reason);
  perform private.write_audit(v_actor, 'staff', 'staff_membership.second_approved', 'internal_staff_membership', v_m.id, v_reason,
    jsonb_build_object('status', 'pending_approval'), jsonb_build_object('status', 'active', 'profile_id', v_m.profile_id));
end;
$$;

create function public.staff_revoke_membership(p_membership_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_m core.internal_staff_memberships%rowtype;
  v_is_admin boolean;
begin
  perform private.require_staff_permission(v_actor, 'staff.membership.revoke');
  -- Serialises administrator removals so two concurrent revocations cannot remove the last two.
  perform pg_catalog.pg_advisory_xact_lock(7230000001);
  select * into v_m from core.internal_staff_memberships where id = p_membership_id for update;
  if not found then
    raise exception 'membership not found' using errcode = 'no_data_found';
  end if;
  if v_m.status not in ('pending_approval', 'active') then
    raise exception 'membership is already revoked' using errcode = 'object_not_in_prerequisite_state';
  end if;
  select r.code = 'administrator' into v_is_admin from core.roles r where r.id = v_m.role_id;
  if v_is_admin and v_m.status = 'active' and private.count_other_valid_administrators(v_m.profile_id) = 0 then
    raise exception 'the last valid administrator cannot be revoked' using errcode = 'object_not_in_prerequisite_state';
  end if;
  update core.internal_staff_memberships set status = 'revoked', revoked_by = v_actor, revoked_at = now()
   where id = v_m.id;
  perform private.record_membership_event(null, v_m.id, 'revoked', v_m.status, 'revoked', v_actor, 'staff', v_reason);
  perform private.write_audit(v_actor, 'staff', 'staff_membership.revoked', 'internal_staff_membership', v_m.id, v_reason,
    jsonb_build_object('status', v_m.status), jsonb_build_object('status', 'revoked', 'profile_id', v_m.profile_id));
end;
$$;

-- Purpose-limited sensitive read: requires a permission and a reason, and is audited in the same transaction
-- as the read. A denied call raises and therefore leaves no audit row (its transaction rolls back).
create function public.staff_get_profile(p_profile_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := private.require_actor(true);
  v_reason text := private.require_reason(p_reason);
  v_result jsonb;
begin
  perform private.require_staff_permission(v_actor, 'profile.read_sensitive');
  select jsonb_build_object(
           'id', p.id, 'display_name', p.display_name, 'given_name', p.given_name, 'family_name', p.family_name,
           'preferred_locale', p.preferred_locale, 'account_status', p.account_status,
           'onboarding_status', p.onboarding_status,
           'contact_points', coalesce((
             select jsonb_agg(jsonb_build_object('kind', c.kind, 'value', c.value_normalized,
                                                 'verified', c.verified_at is not null) order by c.kind)
               from core.profile_contact_points c where c.profile_id = p.id and c.is_current), '[]'::jsonb))
    into v_result from core.profiles p where p.id = p_profile_id;
  if v_result is null then
    raise exception 'profile not found' using errcode = 'no_data_found';
  end if;
  perform private.write_audit(v_actor, 'staff', 'profile.sensitive_read', 'profile', p_profile_id, v_reason, null,
    jsonb_build_object('fields', jsonb_build_array('profile', 'contact_points')));
  return v_result;
end;
$$;

-- Narrow, read-only reference data for signed-in users (no table or schema grants are involved).
create function public.get_reference_delivery_statuses()
returns table (code text, is_terminal boolean, sort_order integer)
language sql stable security definer set search_path = '' as $$
  select s.code, s.is_terminal, s.sort_order from dispatch.delivery_status_catalog s order by s.sort_order
$$;

create function public.get_reference_currencies()
returns table (code text, name text, minor_unit_exponent smallint)
language sql stable security definer set search_path = '' as $$
  select c.code::text, c.name, c.minor_unit_exponent from finance.currencies c where c.is_transactable order by c.code
$$;

-- ---------------------------------------------------------------------------
-- 12. Comments
-- ---------------------------------------------------------------------------
comment on function private.has_staff_permission(uuid, text, text, uuid) is
  'Live-state staff authorization: account, verified contact, membership, role, role-permission and platform scope. Fail closed for any other scope.';
comment on function private.bootstrap_first_administrator(uuid, text, text, text) is
  'One-time operator procedure. Granted to nobody; runs only as the schema owner. See docs/security/first-administrator-bootstrap.md.';
comment on function private.sync_auth_identity() is
  'Trusted Auth trigger: creates the profile and Customer membership, and mirrors contact verification from auth.users.';

-- ---------------------------------------------------------------------------
-- 13. Function privileges. Per-function (no global default-privilege change): every M002 function loses
--     PUBLIC EXECUTE; the 14 client commands are granted to `authenticated` only. service_role, anon and
--     the worker roles keep nothing. Platform roles are handled only if they exist (plain PostgreSQL).
-- ---------------------------------------------------------------------------
do $grants$
declare
  fn regprocedure;
  r text;
  client_commands text[] := array[
    'public.get_my_profile()',
    'public.update_my_profile(text, text, text, text)',
    'public.get_my_access()',
    'public.set_my_role_preference(text)',
    'public.request_role_membership(text)',
    'public.staff_decide_role_membership(uuid, text, text)',
    'public.staff_restrict_role_membership(uuid, text, text)',
    'public.staff_set_account_status(uuid, text, text)',
    'public.staff_grant_membership(uuid, text, text, timestamptz)',
    'public.staff_approve_membership(uuid, text)',
    'public.staff_revoke_membership(uuid, text)',
    'public.staff_get_profile(uuid, text)',
    'public.get_reference_delivery_statuses()',
    'public.get_reference_currencies()'];
  sig text;
begin
  for fn in
    select p.oid::regprocedure from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'private'
  loop
    execute format('revoke all on function %s from public', fn);
    foreach r in array array['anon', 'authenticated', 'service_role', 'payments_worker', 'webhook_ingest', 'reconciliation_worker', 'notification_worker']
    loop
      if exists (select 1 from pg_catalog.pg_roles where rolname = r) then
        execute format('revoke all on function %s from %I', fn, r);
      end if;
    end loop;
  end loop;

  foreach sig in array client_commands
  loop
    fn := sig::regprocedure;
    execute format('revoke all on function %s from public', fn);
    foreach r in array array['anon', 'authenticated', 'service_role', 'payments_worker', 'webhook_ingest', 'reconciliation_worker', 'notification_worker']
    loop
      if exists (select 1 from pg_catalog.pg_roles where rolname = r) then
        execute format('revoke all on function %s from %I', fn, r);
      end if;
    end loop;
    if exists (select 1 from pg_catalog.pg_roles where rolname = 'authenticated') then
      execute format('grant execute on function %s to authenticated', fn);
    end if;
  end loop;
end
$grants$;
