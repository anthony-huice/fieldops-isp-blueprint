# FieldOps — Multi-Tenant FTTH Domain & PostgreSQL RLS Blueprint

[![CI](https://github.com/anthony-huice/fieldops-isp-blueprint/actions/workflows/ci.yml/badge.svg)](https://github.com/anthony-huice/fieldops-isp-blueprint/actions/workflows/ci.yml)
[![TypeScript Strict](https://img.shields.io/badge/TypeScript-Strict-3178C6?style=flat&logo=typescript&logoColor=white)](https://www.typescriptlang.org/)
[![PostgreSQL 16 RLS](https://img.shields.io/badge/PostgreSQL_16-Multi--Tenant_RLS_%2B_RPC-336791?style=flat&logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](./LICENSE)

Blueprint técnico de **dominio TypeScript y arquitectura PostgreSQL/Supabase Multi-Tenant** para operaciones de campo FTTH e inventario serializado de equipos GPON (WMS). Incluye esquema SQL con **Row-Level Security (RLS) sin JOINs entre tablas**, claves foráneas compuestas anti-fugas, RPC transaccional `SECURITY DEFINER` y **pruebas automatizadas de aislamiento contra PostgreSQL 16 en CI**.

> **Alcance explícito:** Este repositorio contiene únicamente la capa de dominio TypeScript y la capa SQL/RLS auditables (extraídas y sanitizadas de una plataforma operativa privada). No incluye código UI de aplicación móvil.

---

## Decisiones clave de arquitectura

1. **Aislamiento Multi-Tenant en PostgreSQL ([`supabase/migrations/001_fieldops_multitenant_rls.sql`](./supabase/migrations/001_fieldops_multitenant_rls.sql)):**
   * `tenant_id` se propaga de forma denormalizada en las tablas operativas con índices B-Tree compuestos (`(tenant_id, phase)`, `(tenant_id, custody_state)`) e índices `GIN` sobre `JSONB`.
   * Las políticas RLS se aplican con `TO authenticated` y envuelven `(SELECT public.current_user_tenant_id())` para que el planificador de PostgreSQL cachee el claim JWT una sola vez por sentencia (`InitPlan`) evitando `JOIN`s por fila.
   * **Anti-escalación de privilegios:** `profiles` separa lectura del tenant, actualización segura del propio perfil (impidiendo que un `field_tech` modifique su propio `role`, `tenant_id` o `abac_permissions`) y gestión administrativa exclusiva para `tenant_admin`.
   * **Claves foráneas compuestas `(tenant_id, id)`:** impiden a nivel relacional asignar un técnico o custodio de otro tenant.
2. **RPC transaccional auditado (`assign_onu_custody`):**
   * Función `SECURITY DEFINER` con `SET search_path = public, pg_temp`, bloqueo de fila `SELECT ... FOR UPDATE`, validación de rol/tenant y registro atómico en `audit_logs`.
3. **Reglas deterministas de dominio ([`src/domain/fieldopsCore.ts`](./src/domain/fieldopsCore.ts)):**
   * Validación de seriales GPON (12 caracteres) y MAC IEEE 802, cálculo geodésico Haversine (caja NAP → domicilio), validación de trazos vectoriales SVG (`M`/`L`) en el gate de cierre de órdenes y máquina de estados de custodia.

---

## Ejecución y pruebas

Requiere **Node.js >= 22.0.0** (y Docker para la suite de aislamiento en PostgreSQL 16).

### 1. Suite de dominio TypeScript
```bash
git clone https://github.com/anthony-huice/fieldops-isp-blueprint.git
cd fieldops-isp-blueprint
npm install
npm run typecheck
npm run build
npm test
```

### 2. Pruebas reales de aislamiento RLS en PostgreSQL 16
```bash
docker compose up -d postgres
PGPASSWORD=fieldops_test_password psql -h localhost -p 54329 -U postgres -d fieldops_test -v ON_ERROR_STOP=1 -f tests/rls_isolation.sql
docker compose down -v
```

*(El workflow de GitHub Actions ejecuta ambas suites automáticamente en cada push.)*

---

## Autor

**Anthony Huice** — Full-Stack Software Engineer  
[LinkedIn](https://www.linkedin.com/in/anthony-huice) · [GitHub](https://github.com/anthony-huice) · [anthonyhuice92@gmail.com](mailto:anthonyhuice92@gmail.com)
