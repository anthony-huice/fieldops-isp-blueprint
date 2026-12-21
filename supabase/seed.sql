-- =============================================================================
-- DEMO SEED DATA FOR BOTH TENANTS (100% FICTITIOUS — ZERO REAL PII)
-- =============================================================================

INSERT INTO public.tenants (id, name, slug)
VALUES
  ('aaaa1111-bbbb-2222-cccc-333333333333', 'FiberNet Demo ISP North', 'fibernet-demo-north'),
  ('dddd4444-eeee-5555-ffff-666666666666', 'OpticWave Demo ISP South', 'opticwave-demo-south')
ON CONFLICT (slug) DO NOTHING;

INSERT INTO public.inventory_items (
  id, tenant_id, model_name, gpon_serial, mac_address, custody_state, hardware_metadata
)
VALUES
  ('10000000-0000-0000-0000-000000000001', 'aaaa1111-bbbb-2222-cccc-333333333333', 'Dual-Band Wi-Fi 6 GPON ONU X6', 'ZTEG1A2B3C4D', 'A0:B1:C2:D3:E4:F5', 'CENTRAL_WAREHOUSE', '{"ports_ge": 4, "pots": 1, "wifi_standard": "802.11ax"}'::JSONB),
  ('10000000-0000-0000-0000-000000000002', 'aaaa1111-bbbb-2222-cccc-333333333333', 'Dual-Band AC1200 GPON ONT', 'HWTC9F8E7D6C', '10:22:33:44:55:66', 'RECEIVED_AT_BRANCH', '{"ports_ge": 4, "wifi_standard": "802.11ac"}'::JSONB),
  ('20000000-0000-0000-0000-000000000001', 'dddd4444-eeee-5555-ffff-666666666666', 'GPON Bridge ONU Lite', 'ALCL00112233', 'AA:BB:CC:DD:EE:01', 'CENTRAL_WAREHOUSE', '{"ports_ge": 2, "wifi_standard": "none"}'::JSONB)
ON CONFLICT (tenant_id, gpon_serial) DO NOTHING;

INSERT INTO public.work_orders (
  id, tenant_id, phase, subscriber_name, technical_payload
)
VALUES
  ('30000000-0000-0000-0000-000000000001', 'aaaa1111-bbbb-2222-cccc-333333333333', 'READY_TO_INSTALL', 'Demo Subscriber North #1', '{"nap_code": "NAP-N-04"}'::JSONB),
  ('40000000-0000-0000-0000-000000000001', 'dddd4444-eeee-5555-ffff-666666666666', 'TECHNICAL_FEASIBILITY', 'Demo Subscriber South #1', '{"nap_code": "NAP-S-12"}'::JSONB)
ON CONFLICT (id) DO NOTHING;
