# Project Memory Index — KopiyanteaPOS

**Last updated:** 2026-12-11 11:20:00 (local WIB)
**Format version:** v1
**Active entries:** 6

## Current State

Versi `1.2.1+35`. Audit hardening **Batch 1 & Batch 2 (Plans 001–011) SELESAI** di `main`: CI gate ketat (`.github/workflows/ci.yml` + `release.yml`), 26 analyzer warnings bersih (`flutter analyze --no-fatal-infos` exit 0), **186/186** Flutter tests + 7 Deno tests hijau, migrasi prod `20261208000001`–`20261208000003` applied & terverifikasi, `keep-alive` prod diamankan dengan shared secret & live 200, sesi Supabase memakai `FlutterSecureStorage`, upload Storage scoped `{organizationId}/...`, `clearOrganizationData()` / sign-out purge / outbox backoff / multi-cashier `pullTransactions` FK / missing outbox enqueues / buat org ke-2 semuanya beres. `20260615000000_rls_rewrite_multitenant.sql` tetap unapplied (terjaga gate S-15).

## Active Decisions

1. Client memakai publishable key (`sb_publishable_...`) — bukan anon key legacy.
2. Org tables (`organizations`, `organization_members`, `subscription_plans`, `organization_subscriptions`) Drift typed + terdaftar di `@DriftDatabase`.
3. Backup dijadwalkan via `supabase-backup.yml` (rclone/GDrive + pg_dump, retensi 30 hari).
4. Migrasi Supabase prod baru di-apply selektif per file (`scripts/supabase-with-token.ps1 db query --remote --yes -f <file>` + `migration repair --status applied --linked --yes <version>`); **jangan `db push` massal** sebelum gate rollout APK S-15 selesai.
5. `keep-alive` Edge Function wajib header `x-keep-alive-secret` (constant-time) dan tidak mengembalikan upstream response body.
6. Upload media Storage memakai prefix `{organizationId}/...`; policy `storage.objects` multi-tenant (`tenant_storage_*`) dipasang di `20260615000000_rls_rewrite_multitenant.sql` agar aktif atomik saat S-15.

## Open Items / Blockers

- **Batch 3 (pre-APK S-15):**
  - Wire `SecureSupabaseLocalStorage` ke `lib/core/sync/background_sync.dart` (saat ini WorkManager isolate belum memakai adapter encrypted storage).
  - Gunakan pinned HTTP client untuk fetch QRIS/logo/menu images (`CachedNetworkImage` + `print_receipt_use_case` + `share_receipt_use_case` + `share_menu_image_use_case`).
  - Tambah characterization tests `SyncRepository` + perbaikan DX/Branch Management sesuai prioritas.
- **Dev Keep-Alive:** Set `KEEP_ALIVE_SECRET` di Supabase dev + `KEEP_ALIVE_DEV_SECRET` di GitHub Actions Secrets, lalu deploy `keep-alive` ke dev.
- **TD-001 workaround (HIGH):** `build_runner` butuh `Remove-Item -Recurse .dart_tool/build` sebelum regen sampai upgrade `freezed 3.x` + `riverpod 3.x`.
- **QA Device Matrix & S-15 Cutover:** Build APK `1.2.1+35`+, jalankan smoke test perangkat fisik, lalu apply `20260615000000_rls_rewrite_multitenant.sql` dan verifikasi `Cek P2-1..P2-4` + `Cek P9-1` di `docs/rls-smoke-checklist.md`.

## Legacy Archive

[`PROJECT_MEMORY.md`](../../PROJECT_MEMORY.md) — kronologis lengkap hingga 2026-07-02. Read-only historical archive.

## Recent Entries

- [2026-12-11 Audit Hardening Batch 1 & 2 + v1.2.1+35](2026-12-11/112000-audit-hardening-batch-1-2.md)
- [2026-09-25 Supabase CLI Token Helper](2026-09-25/130519-supabase-cli-token-helper.md)
- [2026-09-21 M6 QA Matrix Doc](2026-09-21/130710-m6-qa-matrix-doc.md)
- [2026-09-21 M5 Test Hijau RLS Smoke Doc](2026-09-21/130705-m5-test-hijau-rls-smoke-doc.md)
- [2026-09-21 M4 Org Tables Drift Typed](2026-09-21/130700-m4-org-tables-drift-typed.md)
- [2026-09-21 Hardening Sprint M3–M6](2026-09-21/2026-09-21-084300-hardening-sprint-kickoff.md)
