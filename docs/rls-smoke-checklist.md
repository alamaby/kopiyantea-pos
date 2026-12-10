# RLS Smoke Checklist — KopiyanteaPOS

> Panduan smoke test Row Level Security (RLS) di Supabase.
> Jalankan di project **development** (bukan production).
> Gunakan akun uji, bukan admin/postgres.

**Tanggal dibuat:** 2026-09-21
**Latar belakang:** Hardening Backlog Sprint M5 — verifikasi RLS bekerja setelah migrasi `20260615000000_rls_rewrite_multitenant.sql`.

---

## Prasyarat

1. Project Supabase development aktif (tidak pause).
2. Ambil nilai dari environment / GitHub Secrets:
   - `SUPABASE_DEV_URL` → base URL (contoh: `https://xxxxx.supabase.co`)
   - `SUPABASE_DEV_PUBLISHABLE_KEY` → key publik (bukan service_role!)
3. Siapkan dua akun uji:
   - **Owner A** (`owner-a@example.test`) — punya organisasi `org-A`
   - **Owner B** (`owner-b@example.test`) — punya organisasi `org-B`
   - Minimal satu kasir di bawah masing-masing owner.
4. Jangan jalankan curl sebagai postgres superuser — PostgREST bypass RLS saat pakai service_role.

---

## Cek 1 — Owner-write OK

Owner harus bisa menulis data org-nya sendiri lewat REST.

```bash
URL="<SUPABASE_DEV_URL>"
KEY="<SUPABASE_DEV_PUBLISHABLE_KEY>"
JWT="<OWNER_A_JWT>"

# Contoh: insert produk ke org owner A (products.organization_id wajib —
# kolom ditambahkan migrasi multi-tenant; tanpa kolom ini WITH CHECK gagal)
curl -X POST "$URL/rest/v1/products?select=id,name,organization_id" \
  -H "apikey: $KEY" \
  -H "Authorization: Bearer $JWT" \
  -H "Content-Type: application/json" \
  -H "Prefer: return=representation" \
  -d '{"name":"Test Product RLS","base_price":15000,"sku":"RLS-001","organization_id":"<ORG_A_UUID>"}'
```

**Ekspektasi:** HTTP 201 + body berisi row baru dengan `id` dan `organization_id` = org A.
**Gagal jika:** HTTP 403 / 404 — berarti RLS menolak write owner; atau HTTP 400 karena `organization_id` hilang — berarti payload belum sesuai skema multi-tenant.

---

## Cek 2 — Kasir-write Ditolak

Kasir TIDAK boleh menulis produk (hanya owner yang bisa).

```bash
JWT="<CASHIER_A_JWT>"

curl -v -X POST "$URL/rest/v1/products" \
  -H "apikey: $KEY" \
  -H "Authorization: Bearer $JWT" \
  -H "Content-Type: application/json" \
  -d '{"name":"HACK","base_price":0}'
```

**Ekspektasi:** HTTP 403 (Forbidden) atau error RLS deny.
**Gagal jika:** HTTP 201 — kasir berhasil menulis, RLS bocor.

---

## Cek 3 — Isolasi Antar-Org (select)

User org-A TIDAK boleh melihat data org-B.

```bash
# Owner A mencoba membaca semua produk (harusnya cuma milik org-A)
curl "$URL/rest/v1/products?select=id,name,organization_id" \
  -H "apikey: $KEY" \
  -H "Authorization: Bearer $JWT"
```

**Ekspektasi:** Hanya baris dengan `organization_id` milik org-A.
Ulangi dengan JWT owner B → harus dapat himpunan yang terpisah total.

---

## Cek 4 — Anon Ditolak

Request tanpa Authorization header harus ditolak.

```bash
curl -v "$URL/rest/v1/products?limit=1" \
  -H "apikey: $KEY"
```

**Ekspektasi:** HTTP 401 (tanpa JWT) atau HTTP 200 dengan body `[]` kosong bila project mengizinkan anon read tapi policy select menolak semua baris. Keduanya valid — yang penting TIDAK ADA baris data yang bocor.
**Gagal jika:** HTTP 200 + daftar produk berisi baris — RLS tidak aktif untuk anon.

---

## Catatan Penting

- Semua query di atas memakai publishable key (`sb_publishable_...`), **bukan** service_role secret.
- JWT didapat dari response login Supabase (`POST /auth/v1/token?grant_type=password`).
- SQL Editor di dashboard Supabase berjalan sebagai postgres — **melewati RLS**. Jangan gunakan untuk verifikasi RLS.
- Jika ada yang gagal, cek policy di tabel terkait:
  ```sql
  SELECT schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
  FROM pg_policies
  WHERE tablename IN ('products', 'branches', 'transactions');
  ```
- Report temuan ke channel #engineering dan tambahkan ke `docs/adr/` bila perlu policy adjustment.

---

## Pre-S-15 Security Hardening Checks (Plan 002)

Query `SELECT` read-only berikut dijalankan (via MCP read-only atau SQL Editor) setelah `20260615000000_rls_rewrite_multitenant.sql` dan `20261208000001_security_rls_rpc_hardening.sql` diterapkan untuk memastikan seluruh celah multi-tenant telah tertutup.

### Cek P2-1 — Tidak ada policy legacy permisif yang tersisa

Memastikan 9 policy single-tenant yang sebelumnya terlewat (`pending_invitations_owner_all`, 6 policy modifier, dan 2 policy duplikat `tx_item_options_*`) serta `app_users_delete` sudah tidak ada di `pg_policies`.

```sql
SELECT schemaname, tablename, policyname, cmd
FROM pg_policies
WHERE schemaname = 'public'
  AND policyname IN (
    'pending_invitations_owner_all',
    'option_groups_select_all',
    'option_groups_write_owner',
    'options_select_all',
    'options_write_owner',
    'pog_select_all',
    'pog_write_owner',
    'tx_item_options_select',
    'tx_item_options_insert',
    'app_users_delete'
  )
ORDER BY tablename, policyname;
```

**Ekspektasi:** 0 rows.
**Gagal jika:** Ada baris yang muncul — berarti policy permisif legacy masih aktif dan digabung `OR` dengan policy multi-tenant.

### Cek P2-2 — Role `anon` tidak memiliki hak `EXECUTE` pada `claim_invitation_code` dan 6 SaaS helper

```sql
SELECT
  fn_sig,
  has_function_privilege('anon', fn_sig, 'EXECUTE')          AS anon_can_execute,
  has_function_privilege('authenticated', fn_sig, 'EXECUTE') AS auth_can_execute
FROM unnest(ARRAY[
  'public.claim_invitation_code(text, uuid)',
  'public.branch_org_id(uuid)',
  'public.current_user_org_role(uuid)',
  'public.current_user_is_org_member(uuid)',
  'public.current_user_can_manage_org(uuid)',
  'public.current_user_has_branch_access(uuid)',
  'public.current_user_can_manage_branch(uuid)'
]) AS fn_sig
ORDER BY fn_sig;
```

**Ekspektasi:** 7 rows; semua baris memiliki `anon_can_execute = false` dan `auth_can_execute = true`.
**Gagal jika:** Ada baris dengan `anon_can_execute = true` (atau `auth_can_execute = false`).

### Cek P2-3 — Tabel billing/entitlement read-only untuk client & hierarki `organization_members`

Memastikan tidak ada write policy (`cmd <> 'SELECT'`) untuk role `authenticated` pada tabel billing/metering, serta policy hierarki `owner` vs `admin` pada `organization_members` terpasang benar.

```sql
-- 1) Harus 0 rows: tidak boleh ada write policy untuk authenticated pada tabel billing/metering
SELECT tablename, policyname, roles, cmd
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN (
    'organization_subscriptions',
    'branch_subscriptions',
    'usage_counters',
    'entitlement_events'
  )
  AND 'authenticated' = ANY(roles)
  AND cmd <> 'SELECT'
ORDER BY tablename, policyname;

-- 2) Harus memuat organization_members_owner_write + organization_members_admin_manage_staff
--    (dan TIDAK ada organization_members_admin_write)
SELECT tablename, policyname, roles, cmd, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename = 'organization_members'
ORDER BY policyname;
```

**Ekspektasi:**
- Query 1 mengembalikan **0 rows**.
- Query 2 menampilkan `organization_members_admin_manage_staff`, `organization_members_owner_write`, dan `organization_members_select` (tanpa `organization_members_admin_write`).

**Gagal jika:** Query 1 mengembalikan baris, atau `organization_members_admin_write` masih muncul pada Query 2.

### Cek P2-4 — Guard triggers aktif di `pg_trigger` (non-internal)

```sql
SELECT
  n.nspname AS schema_name,
  c.relname AS table_name,
  t.tgname  AS trigger_name,
  t.tgenabled
FROM pg_trigger t
JOIN pg_class c     ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal
  AND n.nspname = 'public'
  AND t.tgname IN (
    'trg_guard_app_users_self_update',
    'trg_guard_organizations_protected_cols'
  )
ORDER BY c.relname, t.tgname;
```

**Ekspektasi:** 2 rows (`app_users.trg_guard_app_users_self_update` dan `organizations.trg_guard_organizations_protected_cols`) dengan `tgenabled = 'O'`.
**Gagal jika:** Kurang dari 2 rows atau trigger dalam status disabled (`'D'`).

### Cek P9-1 — Policy write/update/delete pada storage.objects wajib terikat prefix organization_id

Memastikan seluruh 9 policy legacy single-tenant (`* owner write/update/delete`) pada `storage.objects` sudah terhapus dan digantikan oleh 3 policy `tenant_storage_*` yang memvalidasi prefix UUID organisasi via `current_user_can_manage_org`.

```sql
-- 1) Harus 0 rows: tidak boleh ada policy legacy owner write/update/delete yang tersisa
SELECT schemaname, tablename, policyname, cmd
FROM pg_policies
WHERE schemaname = 'storage'
  AND tablename = 'objects'
  AND policyname IN (
    'product-images owner write',
    'product-images owner update',
    'product-images owner delete',
    'qris-images owner write',
    'qris-images owner update',
    'qris-images owner delete',
    'receipt-logos owner write',
    'receipt-logos owner update',
    'receipt-logos owner delete'
  )
ORDER BY policyname;

-- 2) Harus 3 rows: tenant_storage_insert, tenant_storage_update, tenant_storage_delete
SELECT schemaname, tablename, policyname, roles, cmd, qual, with_check
FROM pg_policies
WHERE schemaname = 'storage'
  AND tablename = 'objects'
  AND policyname IN (
    'tenant_storage_insert',
    'tenant_storage_update',
    'tenant_storage_delete'
  )
ORDER BY policyname;
```

**Ekspektasi:**
- Query 1 mengembalikan **0 rows**.
- Query 2 mengembalikan **3 rows** (`tenant_storage_delete`, `tenant_storage_insert`, `tenant_storage_update`) untuk role `authenticated` dengan pengecekan `current_user_can_manage_org` pada segmen pertama `storage.foldername(name)`.

**Gagal jika:** Query 1 mengembalikan baris legacy yang tersisa, atau Query 2 mengembalikan kurang dari 3 rows.
