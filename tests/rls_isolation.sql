-- =============================================================================
-- POSTGRESQL INTEGRATION TEST: MULTI-TENANT RLS & ANTI-ESCALATION VERIFICATION
-- =============================================================================
-- Runs against a fresh PostgreSQL 16 instance (see docker-compose.yml / CI)
-- using a minimal Supabase `auth` schema shim (`auth.users`, `auth.uid()`, `auth.jwt()`).

\set ON_ERROR_STOP on

-- 1. Minimal Supabase Auth Shim for standalone PostgreSQL testing
CREATE SCHEMA IF NOT EXISTS auth;
CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY);

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID
LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::UUID;
$$;

CREATE OR REPLACE FUNCTION auth.jwt() RETURNS JSONB
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::JSONB, '{}'::JSONB);
$$;

GRANT USAGE ON SCHEMA auth, public TO authenticated;

-- 2. Apply schema & seed
\i supabase/migrations/001_fieldops_multitenant_rls.sql
\i supabase/seed.sql

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;

-- 3. Seed test auth users & profiles across Tenant A and Tenant B
INSERT INTO auth.users (id) VALUES
  ('11111111-0000-0000-0000-000000000001'), -- Tenant A admin
  ('11111111-0000-0000-0000-000000000002'), -- Tenant A field_tech
  ('11111111-0000-0000-0000-000000000099'), -- Tenant A auth user without profile (v_role IS NULL)
  ('22222222-0000-0000-0000-000000000001'); -- Tenant B admin

INSERT INTO public.profiles (id, tenant_id, role, full_name) VALUES
  ('11111111-0000-0000-0000-000000000001', 'aaaa1111-bbbb-2222-cccc-333333333333', 'tenant_admin', 'North Admin'),
  ('11111111-0000-0000-0000-000000000002', 'aaaa1111-bbbb-2222-cccc-333333333333', 'field_tech',   'North Tech'),
  ('22222222-0000-0000-0000-000000000001', 'dddd4444-eeee-5555-ffff-666666666666', 'tenant_admin', 'South Admin');

-- 4. Verify composite FK rejects cross-tenant tech assignment even as superuser
DO $$
BEGIN
  BEGIN
    INSERT INTO public.work_orders (tenant_id, assigned_tech_id, subscriber_name)
    VALUES (
      'aaaa1111-bbbb-2222-cccc-333333333333',
      '22222222-0000-0000-0000-000000000001', -- Tenant B user!
      'Invalid Cross-Tenant Order'
    );
    RAISE EXCEPTION 'FAIL: cross-tenant FK assignment should have been rejected';
  EXCEPTION WHEN foreign_key_violation THEN
    RAISE NOTICE 'PASS: composite FK blocked cross-tenant technician assignment';
  END;
END $$;

-- 5. Switch to authenticated Tenant A field_tech and assert isolation + anti-escalation
BEGIN;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '11111111-0000-0000-0000-000000000002';
SET LOCAL "request.jwt.claims" = '{"app_metadata": {"tenant_id": "aaaa1111-bbbb-2222-cccc-333333333333"}}';

DO $$
DECLARE
  v_tenants INT;
  v_items   INT;
  v_orders  INT;
  v_deleted INT;
  v_updated INT;
BEGIN
  SELECT COUNT(*) INTO v_tenants FROM public.tenants;
  IF v_tenants <> 1 THEN
    RAISE EXCEPTION 'FAIL: expected 1 visible tenant, got %', v_tenants;
  END IF;

  SELECT COUNT(*) INTO v_items FROM public.inventory_items;
  IF v_items <> 2 THEN
    RAISE EXCEPTION 'FAIL: expected 2 visible Tenant A inventory items, got %', v_items;
  END IF;

  SELECT COUNT(*) INTO v_orders FROM public.work_orders;
  IF v_orders <> 1 THEN
    RAISE EXCEPTION 'FAIL: expected 1 visible Tenant A work order, got %', v_orders;
  END IF;

  -- Escalation attempt: field_tech tries to promote themselves to tenant_admin
  BEGIN
    UPDATE public.profiles
    SET role = 'tenant_admin'
    WHERE id = '11111111-0000-0000-0000-000000000002';
    RAISE EXCEPTION 'FAIL: field_tech privilege escalation should have been blocked';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS: RLS blocked field_tech self-escalation to tenant_admin';
  END;

  -- Escalation attempt: field_tech tries to self-escalate abac_permissions
  BEGIN
    UPDATE public.profiles
    SET abac_permissions = '{"can_move_orders": true, "can_assign_stock": true}'::JSONB
    WHERE id = '11111111-0000-0000-0000-000000000002';
    RAISE EXCEPTION 'FAIL: field_tech abac_permissions self-escalation should have been blocked';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS: RLS blocked field_tech self-escalation of abac_permissions';
  END;

  -- Safe self-update: field_tech may still update own non-privileged full_name
  UPDATE public.profiles
  SET full_name = 'North Tech Updated'
  WHERE id = '11111111-0000-0000-0000-000000000002';
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated <> 1 THEN
    RAISE EXCEPTION 'FAIL: expected 1 updated row for safe self-update, got %', v_updated;
  END IF;
  RAISE NOTICE 'PASS: RLS allowed field_tech safe self-update of full_name';

  -- Delete attempt: field_tech tries to delete Tenant A admin
  DELETE FROM public.profiles WHERE id = '11111111-0000-0000-0000-000000000001';
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  IF v_deleted <> 0 THEN
    RAISE EXCEPTION 'FAIL: field_tech deleted % profile(s)', v_deleted;
  END IF;
  RAISE NOTICE 'PASS: RLS blocked field_tech from deleting profiles';

  -- Unauthorized RPC attempt: field_tech cannot assign ONU custody
  BEGIN
    PERFORM public.assign_onu_custody(
      '10000000-0000-0000-0000-000000000001',
      '11111111-0000-0000-0000-000000000002'
    );
    RAISE EXCEPTION 'FAIL: field_tech should not be allowed to call assign_onu_custody';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS: assign_onu_custody rejected non-admin/non-dispatcher caller';
  END;
END $$;
COMMIT;

-- 6. Switch to authenticated user with tenant JWT claim but NO profile row (v_role IS NULL)
BEGIN;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '11111111-0000-0000-0000-000000000099';
SET LOCAL "request.jwt.claims" = '{"app_metadata": {"tenant_id": "aaaa1111-bbbb-2222-cccc-333333333333"}}';

DO $$
BEGIN
  BEGIN
    PERFORM public.assign_onu_custody(
      '10000000-0000-0000-0000-000000000001',
      '11111111-0000-0000-0000-000000000002'
    );
    RAISE EXCEPTION 'FAIL: caller with NULL role (missing profile) should be rejected by assign_onu_custody';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS: assign_onu_custody rejected caller with NULL role (missing profile)';
  END;
END $$;
COMMIT;

-- 7. Switch to Tenant A admin and test transactional assign_onu_custody + audit log + admin ABAC update
BEGIN;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claim.sub" = '11111111-0000-0000-0000-000000000001';
SET LOCAL "request.jwt.claims" = '{"app_metadata": {"tenant_id": "aaaa1111-bbbb-2222-cccc-333333333333"}}';

DO $$
DECLARE
  v_res     public.inventory_items;
  v_logs    INT;
  v_updated INT;
BEGIN
  UPDATE public.profiles
  SET abac_permissions = '{"can_move_orders": true, "can_assign_stock": true}'::JSONB
  WHERE id = '11111111-0000-0000-0000-000000000002';
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated <> 1 THEN
    RAISE EXCEPTION 'FAIL: tenant_admin should be able to update field_tech abac_permissions, updated %', v_updated;
  END IF;
  RAISE NOTICE 'PASS: tenant_admin updated field_tech abac_permissions';
  v_res := public.assign_onu_custody(
    '10000000-0000-0000-0000-000000000001',
    '11111111-0000-0000-0000-000000000002'
  );
  IF v_res.custody_state <> 'ASSIGNED_TO_TECH' THEN
    RAISE EXCEPTION 'FAIL: unexpected custody_state %', v_res.custody_state;
  END IF;

  SELECT COUNT(*) INTO v_logs FROM public.audit_logs WHERE action = 'CUSTODY_ASSIGNED';
  IF v_logs <> 1 THEN
    RAISE EXCEPTION 'FAIL: expected 1 audit_logs row, got %', v_logs;
  END IF;

  -- Cross-tenant item attempt by Tenant A admin must fail
  BEGIN
    PERFORM public.assign_onu_custody(
      '20000000-0000-0000-0000-000000000001', -- Tenant B item!
      '11111111-0000-0000-0000-000000000002'
    );
    RAISE EXCEPTION 'FAIL: cross-tenant inventory assignment should have failed';
  EXCEPTION WHEN no_data_found THEN
    RAISE NOTICE 'PASS: assign_onu_custody isolated Tenant B inventory';
  END;
END $$;
COMMIT;
\echo 'ALL POSTGRESQL RLS & RPC ASSERTIONS PASSED'
