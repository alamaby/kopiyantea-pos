-- Plan 005 — Fix invite-code NOT NULL constraint, usage_counters schema parity,
-- and atomic main-branch provisioning in create_organization_with_owner (ADR-0014).
--
-- Forward-only, non-destructive, and idempotent per ADR-0008.

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 1 — Allow code-based pending_invitations without email/full_name
-- ═══════════════════════════════════════════════════════════════════════════════

-- Business rule: code-based invitations (`invite_type = 'code'`) are redeemed
-- by already-authenticated users entering an 8-char join code, so no recipient
-- email or full_name is known when the owner generates the code. Legacy
-- email-based invitations still require both columns so first-time sign-in can
-- match and pre-populate the invitee's app_users record.
alter table public.pending_invitations
  alter column email drop not null,
  alter column full_name drop not null;

do $$ begin
  if not exists (
    select 1
      from pg_constraint
     where conname = 'pending_invitations_email_invite_fields_check'
  ) then
    alter table public.pending_invitations
      add constraint pending_invitations_email_invite_fields_check
      check (invite_type = 'code' or (email is not null and full_name is not null));
  end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 2 — Schema parity for usage_counters.employee_count_snapshot
-- ═══════════════════════════════════════════════════════════════════════════════

-- Business rule: entitlement metering tracks active employee counts alongside
-- branches/products/transactions; the Drift client DTO already serializes
-- employee_count_snapshot, so Postgres must carry the matching column.
alter table public.usage_counters
  add column if not exists employee_count_snapshot integer not null default 0;

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 3 — Atomic org signup with main branch + access + receipt settings
-- ═══════════════════════════════════════════════════════════════════════════════

-- Business rule (ADR-0014): clients hold no INSERT policy on organization or
-- billing tables, and Bootstrap requires at least one accessible branch before
-- a user can enter POS. Provisioning app_users, organization, owner membership,
-- main branch, user_branch_access, default receipt_settings, and the 30-day
-- Plus trial in a single SECURITY DEFINER transaction prevents newly created
-- owners from landing on `/bootstrap` with zero accessible branches.
create or replace function public.create_organization_with_owner(
  p_name text,
  p_business_type text default 'generic',
  p_phone text default null,
  p_address text default null
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org_id uuid;
  v_branch_id uuid;
  v_now timestamptz := now();
begin
  -- Business rule: only authenticated callers may create an organization, and
  -- the display name must be non-blank after trimming.
  if auth.uid() is null then
    return json_build_object('ok', false, 'error', 'unauthenticated');
  end if;

  if p_name is null or btrim(p_name) = '' then
    return json_build_object('ok', false, 'error', 'name_required');
  end if;

  -- Business rule: brand-new OAuth/magic-link signups have an auth.users row
  -- but may not yet have an app_users row. Upsert it first so FK references
  -- from organizations, organization_members, and user_branch_access succeed.
  insert into public.app_users (
    id, full_name, email, global_role, created_at, updated_at
  ) values (
    auth.uid(),
    coalesce(
      nullif(btrim(auth.jwt() -> 'user_metadata' ->> 'full_name'), ''),
      nullif(split_part(coalesce(auth.jwt() ->> 'email', ''), '@', 1), ''),
      'Owner'
    ),
    nullif(btrim(coalesce(auth.jwt() ->> 'email', '')), ''),
    'owner',
    v_now,
    v_now
  )
  on conflict (id) do nothing;

  insert into public.organizations (
    name, business_type, phone, address, owner_user_id,
    status, trial_ends_at, created_at, updated_at
  ) values (
    btrim(p_name),
    coalesce(p_business_type, 'generic'),
    nullif(btrim(coalesce(p_phone, '')), ''),
    nullif(btrim(coalesce(p_address, '')), ''),
    auth.uid(),
    'active',
    v_now + interval '30 days',
    v_now,
    v_now
  )
  returning id into v_org_id;

  insert into public.organization_members (
    organization_id, user_id, role, status, created_at, updated_at
  ) values (
    v_org_id, auth.uid(), 'owner', 'active', v_now, v_now
  )
  on conflict (organization_id, user_id) do nothing;

  -- Provision the default main branch so the owner can operate POS immediately
  -- after signup (branches.id has no default, so generate UUID explicitly).
  insert into public.branches (
    id, name, address, phone, timezone, is_active, is_main,
    organization_id, created_at, updated_at
  ) values (
    gen_random_uuid(),
    'Cabang Utama',
    nullif(btrim(coalesce(p_address, '')), ''),
    nullif(btrim(coalesce(p_phone, '')), ''),
    'Asia/Jakarta',
    true,
    true,
    v_org_id,
    v_now,
    v_now
  )
  returning id into v_branch_id;

  insert into public.user_branch_access (
    user_id, branch_id, role_at_branch
  ) values (
    auth.uid(), v_branch_id, null
  )
  on conflict (user_id, branch_id) do nothing;

  -- Provision baseline receipt settings for the main branch so thermal receipt
  -- printing works out of the box (receipt_settings.id has no default).
  insert into public.receipt_settings (
    id, branch_id, header_text, footer_text, updated_at
  ) values (
    gen_random_uuid(),
    v_branch_id,
    btrim(p_name),
    'Terima kasih atas kunjungan Anda',
    v_now
  )
  on conflict (branch_id) do nothing;

  -- Every new organization starts on a 30-day Plus trial so entitlement checks
  -- resolve cleanly before the owner upgrades or downgrades.
  insert into public.organization_subscriptions (
    organization_id, plan_code, status,
    trial_ends_at, current_period_start, current_period_end,
    provider, created_at, updated_at
  ) values (
    v_org_id, 'plus', 'trialing',
    v_now + interval '30 days', v_now, v_now + interval '30 days',
    'manual', v_now, v_now
  )
  on conflict (organization_id) do nothing;

  return json_build_object(
    'ok', true,
    'organization_id', v_org_id,
    'organization_name', btrim(p_name),
    'main_branch_id', v_branch_id,
    'main_branch_name', 'Cabang Utama',
    'role', 'owner'
  );
exception
  when others then
    return json_build_object('ok', false, 'error', 'unknown');
end;
$$;

comment on function public.create_organization_with_owner(text, text, text, text) is
  'Atomic signup (ADR-0014): upserts app_users, creates organization + owner '
  'membership + main branch + branch access + default receipt settings + '
  '30-day Plus trial.';

revoke execute on function
  public.create_organization_with_owner(text, text, text, text)
  from anon, public;
grant execute on function
  public.create_organization_with_owner(text, text, text, text)
  to authenticated;
