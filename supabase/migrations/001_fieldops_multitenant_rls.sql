-- =============================================================================
-- FIELDOPS MULTI-TENANT FTTH & WMS BLUEPRINT — POSTGRESQL RLS & RPC SCHEMA
-- =============================================================================
-- Architectural Pattern:
--   `tenant_id` is denormalized across operational tables and indexed via
--   composite B-Tree indexes (`(tenant_id, ...)`). Policies resolve the caller's
--   tenant via `(SELECT public.current_user_tenant_id())` so PostgreSQL caches
--   the JWT claim / lookup once per statement (InitPlan) without cross-table JOINs.
--   Composite foreign keys `(tenant_id, id)` prevent cross-tenant references.
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'fieldops_role') THEN
    CREATE TYPE public.fieldops_role AS ENUM ('tenant_admin', 'dispatcher', 'field_tech');
  END IF;
END $$;

-- 1. TABLE: tenants (Root Organization)
CREATE TABLE IF NOT EXISTS public.tenants (
  id         UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  name       TEXT        NOT NULL,
  slug       TEXT        NOT NULL UNIQUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. TABLE: profiles (Multi-Role Operational Staff)
CREATE TABLE IF NOT EXISTS public.profiles (
  id               UUID                 PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  tenant_id        UUID                 NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  role             public.fieldops_role NOT NULL DEFAULT 'field_tech',
  full_name        TEXT                 NOT NULL,
  abac_permissions JSONB                NOT NULL DEFAULT '{"can_move_orders": true, "can_assign_stock": false}'::JSONB,
  created_at       TIMESTAMPTZ          NOT NULL DEFAULT NOW(),
  UNIQUE (tenant_id, id)
);

CREATE INDEX IF NOT EXISTS idx_profiles_tenant ON public.profiles (tenant_id);
CREATE INDEX IF NOT EXISTS idx_profiles_abac_gin ON public.profiles USING GIN (abac_permissions);

-- 3. TABLE: work_orders (Dynamic Kanban Cards + GPS + Signature)
CREATE TABLE IF NOT EXISTS public.work_orders (
  id                 UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id          UUID        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  assigned_tech_id   UUID        NULL,
  phase              VARCHAR(35) NOT NULL DEFAULT 'SALES_INTAKE',
  subscriber_name    TEXT        NOT NULL,
  technical_payload  JSONB       NOT NULL DEFAULT '{}'::JSONB,
  evidence_urls      TEXT[]      NOT NULL DEFAULT '{}',
  signature_svg      TEXT        NULL,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT fk_work_orders_same_tenant_tech
    FOREIGN KEY (tenant_id, assigned_tech_id)
    REFERENCES public.profiles (tenant_id, id)
);

CREATE INDEX IF NOT EXISTS idx_work_orders_tenant_phase ON public.work_orders (tenant_id, phase);
CREATE INDEX IF NOT EXISTS idx_work_orders_payload_gin ON public.work_orders USING GIN (technical_payload);

-- 4. TABLE: inventory_items (Serialized GPON ONUs / Routers WMS)
CREATE TABLE IF NOT EXISTS public.inventory_items (
  id                 UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id          UUID        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  custodian_tech_id  UUID        NULL,
  model_name         TEXT        NOT NULL,
  gpon_serial        VARCHAR(20) NOT NULL,
  mac_address        VARCHAR(17) NOT NULL,
  custody_state      VARCHAR(30) NOT NULL DEFAULT 'CENTRAL_WAREHOUSE',
  hardware_metadata  JSONB       NOT NULL DEFAULT '{}'::JSONB,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (tenant_id, gpon_serial),
  CONSTRAINT fk_inventory_same_tenant_custodian
    FOREIGN KEY (tenant_id, custodian_tech_id)
    REFERENCES public.profiles (tenant_id, id)
);

CREATE INDEX IF NOT EXISTS idx_inventory_tenant_state ON public.inventory_items (tenant_id, custody_state);
CREATE INDEX IF NOT EXISTS idx_inventory_metadata_gin ON public.inventory_items USING GIN (hardware_metadata);

-- 5. TABLE: audit_logs (Immutable Chronological Traceability)
CREATE TABLE IF NOT EXISTS public.audit_logs (
  id          UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   UUID        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  actor_id    UUID        NULL,
  entity_type VARCHAR(30) NOT NULL,
  entity_id   UUID        NOT NULL,
  action      VARCHAR(50) NOT NULL,
  diff_jsonb  JSONB       NOT NULL DEFAULT '{}'::JSONB,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_tenant_created ON public.audit_logs (tenant_id, created_at DESC);

-- =============================================================================
-- SECURITY HELPERS (pinned search_path, restricted to authenticated callers)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.current_user_tenant_id()
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    NULLIF(auth.jwt() -> 'app_metadata' ->> 'tenant_id', '')::UUID,
    (SELECT p.tenant_id FROM public.profiles p WHERE p.id = auth.uid() LIMIT 1)
  );
$$;

CREATE OR REPLACE FUNCTION public.current_user_role()
RETURNS public.fieldops_role
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p.role FROM public.profiles p WHERE p.id = auth.uid() LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.current_user_abac_permissions()
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p.abac_permissions FROM public.profiles p WHERE p.id = auth.uid() LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.current_user_tenant_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_tenant_id() TO authenticated;

REVOKE ALL ON FUNCTION public.current_user_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_role() TO authenticated;

REVOKE ALL ON FUNCTION public.current_user_abac_permissions() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_abac_permissions() TO authenticated;

-- =============================================================================
-- MULTI-TENANT ROW-LEVEL SECURITY (InitPlan-cached, Role-Enforced)
-- =============================================================================
ALTER TABLE public.tenants         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.work_orders     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs      ENABLE ROW LEVEL SECURITY;

-- tenants: authenticated users can read ONLY their own organization
CREATE POLICY "tenants_select_own"
  ON public.tenants FOR SELECT TO authenticated
  USING (id = (SELECT public.current_user_tenant_id()));

-- profiles: read same tenant; users may update own non-privileged fields without role/tenant/abac_permissions escalation;
-- only tenant_admin can manage roles or delete members within their tenant
CREATE POLICY "profiles_select_same_tenant"
  ON public.profiles FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.current_user_tenant_id()));

CREATE POLICY "profiles_update_self_safe"
  ON public.profiles FOR UPDATE TO authenticated
  USING (
    id = auth.uid()
    AND tenant_id = (SELECT public.current_user_tenant_id())
  )
  WITH CHECK (
    id = auth.uid()
    AND tenant_id = (SELECT public.current_user_tenant_id())
    AND role = (SELECT public.current_user_role())
    AND abac_permissions = (SELECT public.current_user_abac_permissions())
  );

CREATE POLICY "profiles_admin_manage_tenant"
  ON public.profiles FOR ALL TO authenticated
  USING (
    tenant_id = (SELECT public.current_user_tenant_id())
    AND (SELECT public.current_user_role()) = 'tenant_admin'
  )
  WITH CHECK (
    tenant_id = (SELECT public.current_user_tenant_id())
    AND (SELECT public.current_user_role()) = 'tenant_admin'
  );

-- work_orders: same-tenant read/write for authenticated staff; delete restricted to tenant_admin
CREATE POLICY "work_orders_select_tenant"
  ON public.work_orders FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.current_user_tenant_id()));

CREATE POLICY "work_orders_insert_tenant"
  ON public.work_orders FOR INSERT TO authenticated
  WITH CHECK (tenant_id = (SELECT public.current_user_tenant_id()));

CREATE POLICY "work_orders_update_tenant"
  ON public.work_orders FOR UPDATE TO authenticated
  USING (tenant_id = (SELECT public.current_user_tenant_id()))
  WITH CHECK (tenant_id = (SELECT public.current_user_tenant_id()));

CREATE POLICY "work_orders_delete_admin"
  ON public.work_orders FOR DELETE TO authenticated
  USING (
    tenant_id = (SELECT public.current_user_tenant_id())
    AND (SELECT public.current_user_role()) = 'tenant_admin'
  );

-- inventory_items: same-tenant read; mutations restricted to tenant_admin / dispatcher
CREATE POLICY "inventory_select_tenant"
  ON public.inventory_items FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.current_user_tenant_id()));

CREATE POLICY "inventory_manage_ops"
  ON public.inventory_items FOR ALL TO authenticated
  USING (
    tenant_id = (SELECT public.current_user_tenant_id())
    AND (SELECT public.current_user_role()) IN ('tenant_admin', 'dispatcher')
  )
  WITH CHECK (
    tenant_id = (SELECT public.current_user_tenant_id())
    AND (SELECT public.current_user_role()) IN ('tenant_admin', 'dispatcher')
  );

-- audit_logs: append-only via trusted RPCs; read-only within tenant
CREATE POLICY "audit_logs_select_tenant"
  ON public.audit_logs FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.current_user_tenant_id()));

-- =============================================================================
-- TRANSACTIONAL SECURITY DEFINER RPCs
-- =============================================================================
CREATE OR REPLACE FUNCTION public.assign_onu_custody(
  p_item_id UUID,
  p_tech_id UUID
)
RETURNS public.inventory_items
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_tenant_id UUID := public.current_user_tenant_id();
  v_role      public.fieldops_role := public.current_user_role();
  v_item      public.inventory_items;
  v_prev      VARCHAR(30);
BEGIN
  IF v_tenant_id IS NULL OR v_role IS NULL OR v_role NOT IN ('tenant_admin', 'dispatcher') THEN
    RAISE EXCEPTION 'Forbidden: only tenant_admin or dispatcher may assign hardware custody'
      USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = p_tech_id AND tenant_id = v_tenant_id
  ) THEN
    RAISE EXCEPTION 'Technician does not belong to caller tenant'
      USING ERRCODE = '23503';
  END IF;

  SELECT * INTO v_item
  FROM public.inventory_items
  WHERE id = p_item_id AND tenant_id = v_tenant_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory item not found in caller tenant'
      USING ERRCODE = 'P0002';
  END IF;

  v_prev := v_item.custody_state;

  UPDATE public.inventory_items
  SET custodian_tech_id = p_tech_id,
      custody_state = 'ASSIGNED_TO_TECH'
  WHERE id = p_item_id AND tenant_id = v_tenant_id
  RETURNING * INTO v_item;

  INSERT INTO public.audit_logs (tenant_id, actor_id, entity_type, entity_id, action, diff_jsonb)
  VALUES (
    v_tenant_id,
    auth.uid(),
    'inventory_item',
    v_item.id,
    'CUSTODY_ASSIGNED',
    jsonb_build_object(
      'from_state', v_prev,
      'to_state', v_item.custody_state,
      'custodian_tech_id', p_tech_id
    )
  );

  RETURN v_item;
END;
$$;

REVOKE ALL ON FUNCTION public.assign_onu_custody(UUID, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.assign_onu_custody(UUID, UUID) TO authenticated;
