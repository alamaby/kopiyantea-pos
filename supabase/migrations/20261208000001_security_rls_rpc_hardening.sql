-- Pre-S-15 Multi-Tenant Security Hardening (Plan 002)
--
-- Forward-only migration hardening four security surfaces prior to applying
-- 20260615000000_rls_rewrite_multitenant.sql in production:
--   1. Harden public.claim_invitation_code(text, uuid) (search_path, auth.uid()
--      binding, org-verified branch_ids_csv join, role_at_branch mapping,
--      revoke PUBLIC/anon execute).
--   2. Block app_users self-privilege escalation and lockout tampering via a
--      BEFORE UPDATE trigger.
--   3. Lock down SaaS billing/metering tables from client writes, protect
--      organizations billing/ownership columns via trigger, and enforce the
--      owner > admin > staff hierarchy on organization_members.
--   4. Revoke PUBLIC/anon execute on the 6 SaaS SECURITY DEFINER helpers from
--      20260613110000_multi_tenant_saas_expand.sql.
--
-- Non-destructive & idempotent (CREATE OR REPLACE / DROP IF EXISTS).

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 1 — Harden public.claim_invitation_code(p_code text, p_user_id uuid)
-- ═══════════════════════════════════════════════════════════════════════════════

create or replace function public.claim_invitation_code(
  p_code text,
  p_user_id uuid
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inv record;
  v_org_name text;
  v_result json;
begin
  -- Business rule: only an authenticated user claiming for their own auth.uid()
  -- may redeem an invitation code. Prevents callers from forcibly attaching
  -- arbitrary third-party user accounts to an attacker-controlled organization.
  if auth.uid() is null then
    return json_build_object('ok', false, 'error', 'unauthenticated');
  end if;
  if p_user_id is distinct from auth.uid() then
    return json_build_object('ok', false, 'error', 'forbidden');
  end if;

  -- 1. Find the active code-based invitation row and lock it so parallel
  --    claims for the same code (e.g. max_uses > 1) are serialized.
  select *
    into v_inv
    from public.pending_invitations
   where join_code = upper(p_code)
     and invite_type = 'code'
     and status = 'active'
     and (expires_at is null or expires_at > now())
   order by created_at asc
   limit 1
   for update;

  -- Error: code does not exist
  if v_inv is null then
    v_result := json_build_object('ok', false, 'error', 'not_found');
    return v_result;
  end if;

  -- Error: code has expired (defensive; the WHERE already filters)
  if v_inv.expires_at is not null and v_inv.expires_at <= now() then
    v_result := json_build_object('ok', false, 'error', 'expired');
    return v_result;
  end if;

  -- Error: all uses have been consumed
  if v_inv.used_count >= v_inv.max_uses then
    v_result := json_build_object('ok', false, 'error', 'already_exhausted');
    return v_result;
  end if;

  -- Error: user is already a member of this org
  if exists (
    select 1 from public.organization_members
     where organization_id = v_inv.organization_id
       and user_id = auth.uid()
  ) then
    v_result := json_build_object('ok', false, 'error', 'already_member');
    return v_result;
  end if;

  -- 2. Fetch organization name for the return payload
  select name into v_org_name
    from public.organizations
   where id = v_inv.organization_id;

  -- 3. Grant membership
  insert into public.organization_members (
    organization_id,
    user_id,
    role,
    status,
    created_at,
    updated_at
  ) values (
    v_inv.organization_id,
    auth.uid(),
    v_inv.global_role,
    'active',
    now(),
    now()
  )
  on conflict (organization_id, user_id) do update set
    role = excluded.role,
    status = excluded.status,
    updated_at = excluded.updated_at;

  -- 4. Grant branch access (from the CSV stored at creation time).
  --    Business rule: join against public.branches filtered by the invitation's
  --    organization_id so a crafted branch_ids_csv can never grant cross-tenant
  --    branch access, and propagate manager/cashier to role_at_branch so
  --    current_user_can_manage_branch() works for invited branch managers.
  insert into public.user_branch_access (user_id, branch_id, role_at_branch)
  select
    auth.uid(),
    b.id,
    case
      when v_inv.global_role in ('manager', 'cashier') then v_inv.global_role
      else null::text
    end
  from unnest(string_to_array(v_inv.branch_ids_csv, ',')) as bid
  join public.branches b
    on b.id = trim(bid)::uuid
   and b.organization_id = v_inv.organization_id
  where trim(bid) <> ''
  on conflict (user_id, branch_id) do nothing;

  -- 5. Increment consumption counter
  update public.pending_invitations
     set used_count = used_count + 1,
         status = case
                    when used_count + 1 >= max_uses then 'consumed'
                    else 'active'
                  end,
         updated_at = now()
   where id = v_inv.id;

  -- 6. Build success payload
  v_result := json_build_object(
    'ok', true,
    'organization_id', v_inv.organization_id,
    'organization_name', coalesce(v_org_name, ''),
    'role', v_inv.global_role
  );

  return v_result;
end;
$$;

comment on function public.claim_invitation_code(text, uuid) is
  'Claim an open invitation code for the authenticated user (p_user_id must '
  'match auth.uid()). Transaction-safe via row-level locking and enforces '
  'same-organization branch ownership.';

revoke execute on function public.claim_invitation_code(text, uuid) from public, anon;
grant execute on function public.claim_invitation_code(text, uuid) to authenticated;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 2 — Prevent app_users privilege self-escalation via BEFORE UPDATE
-- ═══════════════════════════════════════════════════════════════════════════════

-- Business rule: users may update their own profile fields (e.g., full_name),
-- but MUST NEVER escalate global_role (e.g., cashier -> owner), reactivate a
-- deactivated account (is_active), or reset brute-force lockout counters
-- (failed_login_count / locked_until) on their own row. Enforced via trigger
-- because RLS row predicates alone cannot restrict column-level changes.
create or replace function public.guard_app_users_self_update()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if current_user in ('authenticated', 'anon') and OLD.id = auth.uid() then
    if NEW.global_role is distinct from OLD.global_role
       or NEW.is_active is distinct from OLD.is_active
       or NEW.failed_login_count is distinct from OLD.failed_login_count
       or NEW.locked_until is distinct from OLD.locked_until then
      raise exception 'forbidden_self_privilege_change' using errcode = '42501';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_guard_app_users_self_update on public.app_users;
create trigger trg_guard_app_users_self_update
  before update on public.app_users
  for each row
  execute function public.guard_app_users_self_update();


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 3 — Lock down SaaS billing/entitlement tables & owner vs admin hierarchy
-- ═══════════════════════════════════════════════════════════════════════════════

-- Business rule: subscription state, branch add-on entitlements, usage metering
-- counters, and entitlement audit logs are server/billing-owned records.
-- Authenticated clients may read their own org's records (*_select policies
-- remain intact) but MUST NOT mutate them directly (prevents self-upgrading to
-- paid tiers, zeroing usage counters, or forging audit events).
drop policy if exists organization_subscriptions_admin_write on public.organization_subscriptions;
drop policy if exists branch_subscriptions_admin_write       on public.branch_subscriptions;
drop policy if exists usage_counters_admin_write             on public.usage_counters;
drop policy if exists entitlement_events_admin_insert        on public.entitlement_events;

-- Business rule: org admins/owners may update editable profile columns on
-- public.organizations (name, business_type, address, phone, default_timezone),
-- but MUST NOT transfer ownership (owner_user_id), un-suspend/delete their own
-- tenant (status), or extend their trial window (trial_ends_at) from a client.
create or replace function public.guard_organizations_protected_cols()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if current_user in ('authenticated', 'anon') then
    if NEW.owner_user_id is distinct from OLD.owner_user_id
       or NEW.status is distinct from OLD.status
       or NEW.trial_ends_at is distinct from OLD.trial_ends_at then
      raise exception 'forbidden_organization_protected_column_change' using errcode = '42501';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_guard_organizations_protected_cols on public.organizations;
create trigger trg_guard_organizations_protected_cols
  before update on public.organizations
  for each row
  execute function public.guard_organizations_protected_cols();

-- Business rule: enforce strict role hierarchy on organization_members so an
-- 'admin' can manage store-level staff ('manager', 'cashier') but can NEVER
-- promote themselves to 'owner', create another 'admin', or demote/remove the
-- organization 'owner'. Only the 'owner' holds full membership write authority.
drop policy if exists organization_members_admin_write        on public.organization_members;
drop policy if exists organization_members_owner_write        on public.organization_members;
drop policy if exists organization_members_admin_manage_staff on public.organization_members;

create policy organization_members_owner_write on public.organization_members
  for all to authenticated
  using (public.current_user_org_role(organization_id) = 'owner')
  with check (public.current_user_org_role(organization_id) = 'owner');

create policy organization_members_admin_manage_staff on public.organization_members
  for all to authenticated
  using (
    public.current_user_org_role(organization_id) = 'admin'
    and role in ('manager', 'cashier')
  )
  with check (
    public.current_user_org_role(organization_id) = 'admin'
    and role in ('manager', 'cashier')
  );


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 4 — Revoke PUBLIC/anon execute on SaaS SECURITY DEFINER helpers
-- ═══════════════════════════════════════════════════════════════════════════════

-- Business rule: least-privilege RPC exposure. Unauthenticated (anon/PUBLIC)
-- callers have no business invoking tenant-inspection helpers directly via
-- PostgREST; authenticated users retain EXECUTE for RLS evaluation.
revoke execute on function public.branch_org_id(uuid)                  from public, anon;
grant  execute on function public.branch_org_id(uuid)                  to authenticated;

revoke execute on function public.current_user_org_role(uuid)          from public, anon;
grant  execute on function public.current_user_org_role(uuid)          to authenticated;

revoke execute on function public.current_user_is_org_member(uuid)     from public, anon;
grant  execute on function public.current_user_is_org_member(uuid)     to authenticated;

revoke execute on function public.current_user_can_manage_org(uuid)    from public, anon;
grant  execute on function public.current_user_can_manage_org(uuid)    to authenticated;

revoke execute on function public.current_user_has_branch_access(uuid) from public, anon;
grant  execute on function public.current_user_has_branch_access(uuid) to authenticated;

revoke execute on function public.current_user_can_manage_branch(uuid) from public, anon;
grant  execute on function public.current_user_can_manage_branch(uuid) to authenticated;
