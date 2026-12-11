# Audit Hardening Batch 1 & 2 (Plans 001–011) + Version Bump 1.2.1+35

**Timestamp:** 2026-12-11 11:20:00 (WIB)
**Version:** `1.2.1+35` (from `1.2.0+34`)

## Task / Masalah
Menjalankan audit codebase penuh (`improve` skill) dan menyelesaikan 11 handoff plan prioritas P1 (Batch 1: `006`, `001`–`005`; Batch 2: `007`–`011`) untuk memperbaiki celah keamanan multi-tenant, CI verification gate, correctness void/laporan, isolasi data lokal, sinkronisasi multi-kasir, dan outbox enqueue yang hilang.

## Berkas Penting yang Diubah
- CI & Lint (`44debd1`, `a38d89d`): `.github/workflows/ci.yml`, `.github/workflows/release.yml`, 17 file Dart lint warning fixes.
- Security & Supabase (`6d671ef`, `2b050a7`, `0332fb3`, `954f4ae`, `79164f0`, `a5bf1b4`):
  - `supabase/migrations/20260615000000_rls_rewrite_multitenant.sql` (unapplied pre-S-15: hapus 16 legacy/omitted policies, harden `app_users_self_claim_insert`/`uba_self_claim_insert`, tambah `tenant_storage_*` RLS)
  - `supabase/migrations/20261208000001_security_rls_rpc_hardening.sql` (**applied prod**)
  - `supabase/migrations/20261208000002_void_transaction_check_constraints.sql` (**applied prod**)
  - `supabase/migrations/20261208000003_invite_nullable_usage_and_signup_branch.sql` (**applied prod**)
  - `supabase/functions/keep-alive/{index.ts,handler.ts,index_test.ts}` (**deployed prod**) + `.github/workflows/supabase-ping*.yml`
  - `lib/core/storage/secure_supabase_storage.dart`, `lib/main.dart`, `lib/core/storage/image_upload_service.dart`
  - `docs/rls-smoke-checklist.md` (`Cek P2-1..P2-4`, `Cek P9-1`), `docs/supabase-keep-alive.md`
- Correctness, Sync & Multi-Org (`22da97f`, `19a2336`, `ac25470`):
  - `lib/core/database/app_database.dart` (`clearOrganizationData()` dalam transaksi, urutan FK benar — **TD-002 resolved**)
  - `lib/core/database/daos/{outbox_dao.dart,branch_dao.dart,transaction_dao.dart}`
  - `lib/core/sync/{sync_repository.dart,sync_dtos.dart}`
  - `lib/features/auth/{auth_provider.dart,auth_repository.dart,bootstrap_provider.dart}`
  - `lib/features/onboarding/create_org_screen.dart`, `lib/features/settings/organization_card.dart`, `lib/router.dart`
  - `lib/features/customers/customer_form_screen.dart`, `lib/features/catalog/{product_form_screen.dart,recipe_editor_sheet.dart}`
- Release metadata: `pubspec.yaml` (`1.2.0+34` → `1.2.1+35`).

## Keputusan Teknis / Bisnis
- CI gate ketat (`flutter analyze --no-fatal-infos` + `flutter test`) berlaku di PR/push dan `release.yml`.
- Migrasi prod baru (`20261208000001`–`20261208000003`) di-apply satu per satu via `scripts/supabase-with-token.ps1 db query --remote --yes -f ...` + `migration repair --status applied` agar `20260615000000_rls_rewrite_multitenant.sql` tetap **unapplied** sampai gate rollout APK S-15 terpenuhi.
- `keep-alive` menggunakan shared secret header `x-keep-alive-secret` (constant-time) dan menghilangkan bocoran upstream response body; secret prod sudah tersinkron antara Supabase Edge Functions Secrets dan GitHub Actions Secrets.
- Sesi Supabase + PKCE verifier sekarang disimpan di `FlutterSecureStorage` dengan migrasi satu kali dari `SharedPreferences`.

## Asumsi / Risiko
- `lib/core/sync/background_sync.dart` masih memanggil `Supabase.initialize(...)` tanpa `SecureSupabaseLocalStorage` — akan diperbaiki pada Batch 3 (Plan 012) sebelum build APK rilis S-15.
- Environment **dev** (`supabase-ping-dev.yml`) masih perlu konfigurasi manual `KEEP_ALIVE_SECRET` (Supabase dev) & `KEEP_ALIVE_DEV_SECRET` (GitHub Actions) + deploy `keep-alive` ke dev.
- Legacy pre-S-15 storage objects (`products/...`, `branches/...`, `global/...`) tetap readable secara publik; upload baru wajib `{organizationId}/...`.

## Blocker / Open Items
- **Batch 3 (sebelum APK S-15)**: Fix `background_sync.dart` `SecureSupabaseLocalStorage` wiring, pinned HTTP client untuk QRIS/logo/menu images, dan characterization tests `SyncRepository`.
- **S-15 Cutover**: Build APK `1.2.1+35`+, jalankan QA device matrix, lalu apply `20260615000000_rls_rewrite_multitenant.sql` dan cek `P2-1..P2-4` + `P9-1` di `docs/rls-smoke-checklist.md`.

## Verifikasi yang Dilakukan
- `flutter analyze --no-fatal-infos`: exit 0 (0 errors, 0 warnings).
- `flutter test`: exit 0 (**186/186** tests passed).
- `deno test supabase/functions/keep-alive/index_test.ts`: exit 0 (7/7 passed).
- Live Supabase prod verification (`--remote --read-only`) untuk `20261208000001`–`20261208000003` + live HTTP `401` unauth & GitHub Actions `success` (`48532981467`) untuk `keep-alive`.

## Proposed Conventional Commit
`chore(release): bump version to 1.2.1+35 and update project memory`

## Link Terkait
- `docs/rls-smoke-checklist.md`
- `docs/supabase-keep-alive.md`
- `plans/2026-09-25-saas-multitenant-server-first-plan.md`
