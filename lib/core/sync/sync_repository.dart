import 'dart:convert';

import 'package:drift/drift.dart' show InsertMode, Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../features/auth/auth_provider.dart';
import '../database/app_database.dart';
import '../database/daos/company_settings_dao.dart';
import '../database/daos/dao_providers.dart';
import '../database/database_provider.dart';
import '../domain/enums.dart';
import '../logging/app_logger.dart';
import 'sync_dtos.dart';

/// True when a Supabase error indicates the server lacks the
/// `organization_id` column/table (single-tenant prod) and the caller
/// should retry without the org filter instead of failing.
bool shouldFallbackToUnfiltered(Object e) {
  final s = e.toString();
  return s.contains('organization_id') ||
      s.contains('42703') ||
      s.contains('PGRST');
}

/// Result counters from a sync push pass.
class PushSummary {
  const PushSummary({required this.pushed, required this.failed});
  final int pushed;
  final int failed;
}

/// Ensures every `cashier_id` referenced by [txList] exists in local `app_users`
/// before upserting [txList] into Drift's `transactions` table.
///
/// Business rule: multi-cashier POS branches pull transactions rung up by
/// teammates and former staff. Because `transactions.cashier_id` enforces a
/// strict SQLite FK to `app_users(id)`, missing cashiers are fetched via
/// [fetchUsersByIds] first, and any still-unresolvable ID (e.g. a removed
/// former employee excluded by RLS) gets an inactive local placeholder so
/// historical sales & reports remain intact instead of crashing sync.
Future<({List<String> upsertedTxIds, int upserted, int errors})>
    upsertPulledTransactions({
  required AppDatabase db,
  required List<Map<String, dynamic>> txList,
  required Future<List<Map<String, dynamic>>> Function(List<String> ids)
      fetchUsersByIds,
  Logger? logger,
}) async {
  if (txList.isEmpty) {
    return (upsertedTxIds: <String>[], upserted: 0, errors: 0);
  }

  final cashierIds = <String>{
    for (final json in txList)
      if (json['cashier_id'] is String &&
          (json['cashier_id'] as String).trim().isNotEmpty)
        json['cashier_id'] as String,
  };

  if (cashierIds.isNotEmpty) {
    final existingUsers = await (db.select(db.appUsers)
          ..where((u) => u.id.isIn(cashierIds)))
        .get();
    final existingIds = existingUsers.map((u) => u.id).toSet();
    final missingIds = cashierIds.difference(existingIds);

    if (missingIds.isNotEmpty) {
      try {
        final fetched = await fetchUsersByIds(missingIds.toList());
        for (final userJson in fetched) {
          try {
            final userId = userJson['id'] as String?;
            await db
                .into(db.appUsers)
                .insertOnConflictUpdate(appUserFromJson(userJson));
            if (userId != null) {
              missingIds.remove(userId);
            }
          } catch (e) {
            logger?.w(
              '[Sync] upsert fetched cashier failed (will use placeholder)',
              error: e,
            );
          }
        }
      } catch (e) {
        logger?.w(
          '[Sync] fetchUsersByIds failed (falling back to placeholders)',
          error: e,
        );
      }

      // Business rule: former staff removed from organization_members may be
      // hidden by RLS while their historical transactions remain. Insert an
      // inactive placeholder with epoch timestamps using insertOrIgnore so we
      // never overwrite a real profile and pullMasterData can still upgrade it
      // later if the user is re-invited.
      if (missingIds.isNotEmpty) {
        final fallbackTime =
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
        for (final missingId in missingIds) {
          var snapshotName = 'Former Staff';
          for (final tx in txList) {
            if (tx['cashier_id'] == missingId) {
              final raw = tx['cashier_name_snapshot'] as String?;
              if (raw != null && raw.trim().isNotEmpty) {
                snapshotName = raw.trim();
                break;
              }
            }
          }
          await db.into(db.appUsers).insert(
                AppUsersCompanion.insert(
                  id: missingId,
                  fullName: snapshotName,
                  globalRole: GlobalRole.cashier,
                  isActive: const Value(false),
                  createdAt: fallbackTime,
                  updatedAt: fallbackTime,
                ),
                mode: InsertMode.insertOrIgnore,
              );
        }
      }
    }
  }

  final upsertedTxIds = <String>[];
  var upserted = 0;
  var errors = 0;

  for (final json in txList) {
    try {
      await db
          .into(db.transactions)
          .insertOnConflictUpdate(transactionFromJson(json));
      upsertedTxIds.add(json['id'] as String);
      upserted++;
    } catch (e) {
      logger?.w(
        '[Sync] pull transaction row failed (skipping ${json['id']})',
        error: e,
      );
      errors++;
    }
  }

  return (upsertedTxIds: upsertedTxIds, upserted: upserted, errors: errors);
}

/// Orchestrates pull (Supabase → local Drift) + push (local → Supabase).
///
/// MVP scope:
/// - **Push:** transactions + items + linked inventory_movements + customers
///   (driven by the outbox table). Idempotent via UUID v7 + ON CONFLICT DO NOTHING.
/// - **Pull:** user auth context only — current `app_users` row,
///   `user_branch_access`, accessible `branches`. Master data (products,
///   inventory, recipes, settings) deferred to a later iteration.
///
/// Server is the authoritative source for `cached_stock` (updated by trigger
/// 008). Outbox payload only carries the id; this repo re-fetches from local
/// Drift at push time so the local DB stays the single source of truth.
class SyncRepository {
  SyncRepository(this._ref);

  final Ref _ref;
  final Logger _log = AppLogger.instance;

  AppDatabase get _db => _ref.read(databaseProvider);

  SupabaseClient? get _sb {
    try {
      return Supabase.instance.client;
    } catch (_) {
      return null;
    }
  }

  // ── PULL ────────────────────────────────────────────────────────────────────

  /// Pulls the auth context (user row + branch access + branches) for [userId].
  /// Called right after Supabase signin so the existing `_resolveAppUser` lookup
  /// against local Drift succeeds for first-time logins on this device.
  Future<bool> pullMyAuthContext(String userId) async {
    final sb = _sb;
    if (sb == null) {
      _log.w('[Sync] no supabase — skip pullMyAuthContext');
      return false;
    }

    try {
      final dao = _ref.read(branchDaoProvider);

      // 1. app_users row
      final userJson =
          await sb.from('app_users').select().eq('id', userId).maybeSingle();
      if (userJson == null) {
        _log.w('[Sync] user $userId not found in app_users on Supabase');
        return false;
      }
      await dao.upsertUser(appUserFromJson(userJson));

      // 2. user_branch_access rows from server. Keep these in memory first:
      // local Drift has FK(user_branch_access.branch_id -> branches.id), so
      // inserting access before its branch exists breaks first-login bootstrap
      // on a fresh device.
      final accessRows =
          await sb.from('user_branch_access').select().eq('user_id', userId);
      final accessList = (accessRows as List).cast<Map<String, dynamic>>();

      // 3. Branches the user has access to
      final branchIds =
          accessList.map((r) => r['branch_id'] as String).toList();
      if (branchIds.isNotEmpty) {
        final branchesJson =
            await sb.from('branches').select().inFilter('id', branchIds);
        final branches = (branchesJson as List).cast<Map<String, dynamic>>();
        for (final json in branches) {
          await dao.upsertBranch(branchFromJson(json));
        }
      }

      // 4. Access rows, after branches exist locally.
      for (final row in accessList) {
        await dao.upsertUserBranchAccess(userBranchAccessFromJson(row));
      }

      // 5. Organization memberships for this user (FEAT-002).
      // Guarded: single-tenant prod has no org tables yet — skip without
      // failing steps 1-4.
      var orgMemberList = <Map<String, dynamic>>[];
      try {
        final orgMemberRows = await sb
            .from('organization_members')
            .select()
            .eq('user_id', userId)
            .eq('status', 'active');
        final orgDao = _ref.read(organizationDaoProvider);
        for (final row
            in (orgMemberRows as List).cast<Map<String, dynamic>>()) {
          await orgDao.upsertOrganizationMember(
              organizationMemberFromJson(row));
        }
        orgMemberList =
            (orgMemberRows as List).cast<Map<String, dynamic>>().toList();
      } catch (e) {
        _log.w(
            '[Sync] org context pull skipped (single-tenant prod)',
            error: e);
      }

      // 6. Organizations the user belongs to.
      final orgIds = orgMemberList
          .map((r) => r['organization_id'] as String)
          .toList();
      if (orgIds.isNotEmpty) {
        try {
          final orgsJson =
              await sb.from('organizations').select().inFilter('id', orgIds);
          final orgDao = _ref.read(organizationDaoProvider);
          for (final json in (orgsJson as List).cast<Map<String, dynamic>>()) {
            await orgDao.upsertOrganization(
                organizationFromJson(json));
          }
        } catch (e) {
          _log.w(
              '[Sync] organizations pull skipped (single-tenant prod)',
              error: e);
        }
      }

      _log.i('[Sync] pulled auth context for $userId '
          '(${accessList.length} access rows, ${orgIds.length} orgs)');
      return true;
    } catch (e, st) {
      _log.e('[Sync] pullMyAuthContext failed', error: e, stackTrace: st);
      return false;
    }
  }

  /// Pulls master/operational data for the given branches:
  /// - products (chain-wide; RLS filters)
  /// - branch_products (scoped to branchIds)
  /// - option_groups + options + product_option_groups (modifier master)
  /// - inventory_items + product_recipes (scoped)
  /// - receipt_settings (scoped)
  /// - customers (chain-wide)
  ///
  /// Conflict resolution: master data uses LWW (server `updated_at` wins) via
  /// `insertOnConflictUpdate`. Inventory cached_stock comes from server
  /// (authoritative — reconciled by trigger 008).
  Future<({int upserted, int errors})> pullMasterData({
    required List<String> branchIds,
    String? organizationId,
  }) async {
    // orgId nullable: single-tenant prod has no organization_id column.
    final orgId = organizationId ?? _ref.read(currentOrganizationIdProvider);
    final sb = _sb;
    if (sb == null) {
      _log.w('[Sync] no supabase — skip pullMasterData');
      return (upserted: 0, errors: 0);
    }
    if (branchIds.isEmpty) return (upserted: 0, errors: 0);

    var upserted = 0;
    var errors = 0;

    // ── branches (re-pull for the user's accessible branches) ──
    // Without this, tax-rate / QRIS-image edits done on another device
    // won't reach this one until the user signs out + back in. Branches
    // the user already has access to are pulled here on every sync.
    try {
      final dao = _ref.read(branchDaoProvider);
      List<Map<String, dynamic>> branchList;
      try {
        final rows = orgId == null
            ? await sb.from('branches').select().inFilter('id', branchIds)
            : await sb
                .from('branches')
                .select()
                .eq('organization_id', orgId)
                .inFilter('id', branchIds);
        branchList = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w('[Sync] pull branches without org filter (fallback)',
            error: e);
        final rows =
            await sb.from('branches').select().inFilter('id', branchIds);
        branchList = (rows as List).cast<Map<String, dynamic>>();
      }
      for (final json in branchList) {
        await dao.upsertBranch(branchFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull branches failed', error: e);
      errors++;
    }

    // ── app_users (org/branch teammates) ──
    // Business rule: multi-cashier branches pull transactions authored by
    // teammates; hydrating visible app_users here satisfies the local
    // transactions.cashier_id FK before pullTransactions() runs. RLS
    // app_users_select already scopes rows to self + teammates in shared
    // orgs/branches (app_users has no organization_id column).
    try {
      final rows = await sb.from('app_users').select();
      final dao = _ref.read(branchDaoProvider);
      for (final json in (rows as List).cast<Map<String, dynamic>>()) {
        await dao.upsertUser(appUserFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull app_users failed', error: e);
      errors++;
    }

    // ── categories (chain-wide) — pull SEBELUM products supaya picker punya
    // registry lengkap begitu produk masuk.
    try {
      List<Map<String, dynamic>> catList;
      try {
        final rows = orgId == null
            ? await sb.from('categories').select()
            : await sb.from('categories').select().eq('organization_id', orgId);
        catList = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w('[Sync] pull categories without org filter (fallback)',
            error: e);
        final rows = await sb.from('categories').select();
        catList = (rows as List).cast<Map<String, dynamic>>();
      }
      final dao = _ref.read(categoryDaoProvider);
      for (final json in catList) {
        try {
          await dao.upsert(categoryFromJson(json));
          upserted++;
        } catch (e) {
          // UNIQUE(name) bisa konflik kalau device ini sudah punya kategori
          // dengan nama sama tapi id berbeda (race lokal sebelum sync
          // pertama). Skip per-row, biar tidak gagal seluruh pull.
          _log.w('[Sync] pull category row failed (skipping)', error: e);
          errors++;
        }
      }
    } catch (e) {
      _log.w('[Sync] pull categories failed', error: e);
      errors++;
    }

    // ── products (chain-wide) ──
    try {
      List<Map<String, dynamic>> prodList;
      try {
        final rows = orgId == null
            ? await sb.from('products').select()
            : await sb.from('products').select().eq('organization_id', orgId);
        prodList = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w('[Sync] pull products without org filter (fallback)',
            error: e);
        final rows = await sb.from('products').select();
        prodList = (rows as List).cast<Map<String, dynamic>>();
      }
      final catalogDao = _ref.read(catalogDaoProvider);
      for (final json in prodList) {
        await catalogDao.upsertProduct(productFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull products failed', error: e);
      errors++;
    }

    // ── branch_products (scoped) ──
    try {
      final rows = await sb
          .from('branch_products')
          .select()
          .inFilter('branch_id', branchIds);
      final catalogDao = _ref.read(catalogDaoProvider);
      for (final json in (rows as List).cast<Map<String, dynamic>>()) {
        await catalogDao.upsertBranchProduct(branchProductFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull branch_products failed', error: e);
      errors++;
    }

    // ── modifiers (chain-wide master + product bindings) ──
    // Pull after products so product_option_groups FK rows can land safely.
    try {
      final dao = _ref.read(optionDaoProvider);

      List<Map<String, dynamic>> groupList;
      try {
        final groupRows = orgId == null
            ? await sb.from('option_groups').select()
            : await sb
                .from('option_groups')
                .select()
                .eq('organization_id', orgId);
        groupList = (groupRows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w('[Sync] pull option_groups without org filter (fallback)',
            error: e);
        final groupRows = await sb.from('option_groups').select();
        groupList = (groupRows as List).cast<Map<String, dynamic>>();
      }
      for (final json in groupList) {
        await dao.upsertGroup(optionGroupFromJson(json));
        upserted++;
      }

      List<Map<String, dynamic>> optList;
      try {
        final optionRows = orgId == null
            ? await sb.from('options').select()
            : await sb.from('options').select().eq('organization_id', orgId);
        optList = (optionRows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w('[Sync] pull options without org filter (fallback)', error: e);
        final optionRows = await sb.from('options').select();
        optList = (optionRows as List).cast<Map<String, dynamic>>();
      }
      for (final json in optList) {
        await dao.upsertOption(optionFromJson(json));
        upserted++;
      }

      List<Map<String, dynamic>> bindList;
      try {
        final bindingRows = orgId == null
            ? await sb.from('product_option_groups').select()
            : await sb
                .from('product_option_groups')
                .select()
                .eq('organization_id', orgId);
        bindList = (bindingRows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w(
            '[Sync] pull product_option_groups without org filter (fallback)',
            error: e);
        final bindingRows = await sb.from('product_option_groups').select();
        bindList = (bindingRows as List).cast<Map<String, dynamic>>();
      }
      for (final json in bindList) {
        await _db
            .into(_db.productOptionGroups)
            .insertOnConflictUpdate(productOptionGroupFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull modifiers failed', error: e);
      errors++;
    }

    // ── inventory_items (scoped) ──
    try {
      final rows = await sb
          .from('inventory_items')
          .select()
          .inFilter('branch_id', branchIds);
      final invDao = _ref.read(inventoryDaoProvider);
      for (final json in (rows as List).cast<Map<String, dynamic>>()) {
        await invDao.upsertItem(inventoryItemFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull inventory_items failed', error: e);
      errors++;
    }

    // ── product_recipes (scoped) ──
    try {
      final rows = await sb
          .from('product_recipes')
          .select()
          .inFilter('branch_id', branchIds);
      final invDao = _ref.read(inventoryDaoProvider);
      for (final json in (rows as List).cast<Map<String, dynamic>>()) {
        await invDao.upsertRecipe(productRecipeFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull product_recipes failed', error: e);
      errors++;
    }

    // ── receipt_settings (scoped) ──
    try {
      final rows = await sb
          .from('receipt_settings')
          .select()
          .inFilter('branch_id', branchIds);
      for (final json in (rows as List).cast<Map<String, dynamic>>()) {
        await _db
            .into(_db.receiptSettings)
            .insertOnConflictUpdate(receiptSettingFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull receipt_settings failed', error: e);
      errors++;
    }

    // ── company_settings (chain-wide) ──
    try {
      List<Map<String, dynamic>> csList;
      try {
        final rows = orgId == null
            ? await sb.from('company_settings').select()
            : await sb
                .from('company_settings')
                .select()
                .eq('organization_id', orgId);
        csList = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w(
            '[Sync] pull company_settings without org filter (fallback)',
            error: e);
        try {
          final rows = await sb.from('company_settings').select();
          csList = (rows as List).cast<Map<String, dynamic>>();
        } catch (e2) {
          // Table may not exist on single-tenant prod yet — skip quietly.
          _log.w('[Sync] pull company_settings skipped', error: e2);
          csList = <Map<String, dynamic>>[];
        }
      }
      final dao = _ref.read(companySettingsDaoProvider);
      for (final json in csList) {
        await dao.upsert(companySettingsFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull company_settings failed', error: e);
      errors++;
    }

    // ── customers (chain-wide) ──
    try {
      List<Map<String, dynamic>> custList;
      try {
        final rows = orgId == null
            ? await sb.from('customers').select()
            : await sb.from('customers').select().eq('organization_id', orgId);
        custList = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w('[Sync] pull customers without org filter (fallback)',
            error: e);
        final rows = await sb.from('customers').select();
        custList = (rows as List).cast<Map<String, dynamic>>();
      }
      final custDao = _ref.read(customerDaoProvider);
      for (final json in custList) {
        await custDao.upsertCustomer(customerFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull customers failed', error: e);
      errors++;
    }

    // ── bank_accounts (FEAT-015, global) ──
    try {
      List<Map<String, dynamic>> bankList;
      try {
        final rows = orgId == null
            ? await sb.from('bank_accounts').select()
            : await sb
                .from('bank_accounts')
                .select()
                .eq('organization_id', orgId);
        bankList = (rows as List).cast<Map<String, dynamic>>();
      } catch (e) {
        if (!shouldFallbackToUnfiltered(e)) rethrow;
        _log.w(
            '[Sync] pull bank_accounts without org filter (fallback)',
            error: e);
        final rows = await sb.from('bank_accounts').select();
        bankList = (rows as List).cast<Map<String, dynamic>>();
      }
      final dao = _ref.read(bankAccountDaoProvider);
      for (final json in bankList) {
        await dao.upsert(bankAccountFromJson(json));
        upserted++;
      }
    } catch (e) {
      _log.w('[Sync] pull bank_accounts failed', error: e);
      errors++;
    }

    // ── usage_counters (FEAT-002 Phase 6, org-scoped) ──
    try {
      if (orgId == null) {
        _log.w('[Sync] pull usage_counters skipped (no organizationId)');
      } else {
        List<Map<String, dynamic>> ucList;
        try {
          final rows = await sb
              .from('usage_counters')
              .select()
              .eq('organization_id', orgId);
          ucList = (rows as List).cast<Map<String, dynamic>>();
        } catch (e) {
          if (!shouldFallbackToUnfiltered(e)) rethrow;
          _log.w('[Sync] pull usage_counters skipped (single-tenant prod)',
              error: e);
          ucList = <Map<String, dynamic>>[];
        }
        final dao = _ref.read(usageCounterDaoProvider);
        for (final json in ucList) {
          await dao.upsert(usageCounterFromJson(json));
          upserted++;
        }
      }
    } catch (e) {
      _log.w('[Sync] pull usage_counters failed', error: e);
      errors++;
    }

    _log.i('[Sync] master pull — $upserted upserted, $errors errors');
    return (upserted: upserted, errors: errors);
  }

  /// Pulls recent transactions (+ items + linked inventory_movements) for the
  /// given branches. Used so transactions made on other devices show in the
  /// local Transaksi screen.
  ///
  /// MVP: last [limit] transactions ordered by client_created_at DESC, no
  /// incremental cursor yet. Inventory cached_stock is NOT recomputed from
  /// pulled movements — `pullMasterData` already grabs server's authoritative
  /// cached_stock via inventory_items.
  Future<({int upserted, int errors})> pullTransactions({
    required List<String> branchIds,
    String? organizationId,
    int limit = 100,
  }) async {
    final orgId = organizationId ?? _ref.read(currentOrganizationIdProvider);
    final sb = _sb;
    if (sb == null || branchIds.isEmpty) {
      return (upserted: 0, errors: 0);
    }

    var upserted = 0;
    var errors = 0;

    try {
      // ── transactions ──
      final txRows = await sb
          .from('transactions')
          .select()
          .inFilter('branch_id', branchIds)
          .order('client_created_at', ascending: false)
          .limit(limit);
      final txList = (txRows as List).cast<Map<String, dynamic>>();
      final txResult = await upsertPulledTransactions(
        db: _db,
        txList: txList,
        fetchUsersByIds: (ids) async {
          final rows =
              await sb.from('app_users').select().inFilter('id', ids);
          return (rows as List).cast<Map<String, dynamic>>();
        },
        logger: _log,
      );
      upserted += txResult.upserted;
      errors += txResult.errors;
      final txIds = txResult.upsertedTxIds;

      if (txIds.isNotEmpty) {
        // ── transaction_items ──
        final itemRows = await sb
            .from('transaction_items')
            .select()
            .inFilter('transaction_id', txIds);
        for (final json in (itemRows as List).cast<Map<String, dynamic>>()) {
          try {
            await _db
                .into(_db.transactionItems)
                .insertOnConflictUpdate(transactionItemFromJson(json));
            upserted++;
          } catch (e) {
            _log.w(
              '[Sync] pull transaction_item row failed (skipping)',
              error: e,
            );
            errors++;
          }
        }

        // ── inventory_movements (reference_id = txId) ──
        final movRows = await sb
            .from('inventory_movements')
            .select()
            .inFilter('reference_id', txIds);
        for (final json in (movRows as List).cast<Map<String, dynamic>>()) {
          try {
            await _db
                .into(_db.inventoryMovements)
                .insertOnConflictUpdate(inventoryMovementFromJson(json));
            upserted++;
          } catch (e) {
            _log.w(
              '[Sync] pull inventory_movement row failed (skipping)',
              error: e,
            );
            errors++;
          }
        }

        // ── customer_point_ledger (transaction-linked loyalty audit) ──
        List<Map<String, dynamic>> pointList;
        try {
          final pointRows = orgId == null
              ? await sb
                  .from('customer_point_ledger')
                  .select()
                  .inFilter('transaction_id', txIds)
              : await sb
                  .from('customer_point_ledger')
                  .select()
                  .eq('organization_id', orgId)
                  .inFilter('transaction_id', txIds);
          pointList = (pointRows as List).cast<Map<String, dynamic>>();
        } catch (e) {
          if (!shouldFallbackToUnfiltered(e)) rethrow;
          _log.w(
            '[Sync] pull customer_point_ledger without org filter (fallback)',
            error: e,
          );
          final pointRows = await sb
              .from('customer_point_ledger')
              .select()
              .inFilter('transaction_id', txIds);
          pointList = (pointRows as List).cast<Map<String, dynamic>>();
        }
        for (final json in pointList) {
          try {
            await _db
                .into(_db.customerPointLedgers)
                .insertOnConflictUpdate(customerPointLedgerFromJson(json));
            upserted++;
          } catch (e) {
            _log.w(
              '[Sync] pull customer_point_ledger row failed (skipping)',
              error: e,
            );
            errors++;
          }
        }
      }

      _log.i(
          '[Sync] tx pull — ${txList.length} tx, $upserted total rows upserted');
    } catch (e, st) {
      _log.e('[Sync] pullTransactions failed', error: e, stackTrace: st);
      errors++;
    }

    return (upserted: upserted, errors: errors);
  }

  /// FEAT-006 — pull a pending invitation matching [email] so the local claim
  /// flow can fan it out into `app_users` + `user_branch_access`. Returns
  /// true when an invitation was upserted.
  Future<bool> pullPendingInvitationByEmail(String email) async {
    final sb = _sb;
    if (sb == null) return false;
    try {
      final json = await sb
          .from('pending_invitations')
          .select()
          .eq('email', email)
          .maybeSingle();
      if (json == null) return false;
      await _ref.read(branchDaoProvider).upsertPendingInvitation(
            pendingInvitationFromJson(json),
          );
      return true;
    } catch (e) {
      _log.w('[Sync] pullPendingInvitationByEmail failed', error: e);
      return false;
    }
  }

  // ── PUSH ────────────────────────────────────────────────────────────────────

  /// Drains the outbox in dependency-aware order. Each item is routed by `entityType`:
  /// - transaction → push tx header + items + related inventory_movements
  /// - customer → push customer row (LWW)
  /// Children of a transaction (items, movements) are NOT enqueued
  /// separately — they ride on the parent push.
  Future<PushSummary> pushOutbox() async {
    final sb = _sb;
    if (sb == null) return const PushSummary(pushed: 0, failed: 0);

    final outboxDao = _ref.read(outboxDaoProvider);
    final pending = [...await outboxDao.getPendingItems(limit: 100)]
      ..sort(_compareOutboxPushOrder);

    var pushed = 0;
    var failed = 0;

    for (final item in pending) {
      try {
        final payload = jsonDecode(item.payload) as Map<String, dynamic>;
        // Composite-key entities (userBranchAccess, productOptionGroup) do
        // NOT carry a top-level 'id' — they identify rows by (a,b). Cast
        // nullable here so those payloads don't crash before reaching the
        // composite-aware push function.
        final id = payload['id'] as String?;

        switch (item.entityType) {
          case OutboxEntityType.transaction:
            await _pushTransaction(id!);
          case OutboxEntityType.customer:
            await _pushCustomer(id!);
          case OutboxEntityType.branch:
            await _pushBranch(id!);
          case OutboxEntityType.inventoryItem:
            await _pushInventoryItem(id!);
          case OutboxEntityType.inventoryMovement:
            // Standalone movements (FEAT-005 manual adjustments) push here;
            // transaction-attached movements ride on parent push and are
            // marked done without a separate call (handled by the parent push
            // when this case fires for a tx child id, the lookup returns null
            // so we skip).
            await _pushInventoryMovementIfStandalone(id!);
          case OutboxEntityType.appUser:
            await _pushAppUser(id!);
          case OutboxEntityType.userBranchAccess:
            // payload carries both user_id + branch_id for the composite key
            await _pushUserBranchAccess(payload);
          case OutboxEntityType.pendingInvitation:
            await _pushPendingInvitation(id!);
          case OutboxEntityType.optionGroup:
            await _pushOptionGroup(id!);
          case OutboxEntityType.optionItem:
            await _pushOption(id!);
          case OutboxEntityType.productOptionGroup:
            // payload carries both product_id + option_group_id
            await _pushProductOptionGroup(payload);
          case OutboxEntityType.receiptSetting:
            await _pushReceiptSetting(id!);
          case OutboxEntityType.product:
            await _pushProduct(id!);
          case OutboxEntityType.branchProduct:
            // payload carries product_id + branch_id composite
            await _pushBranchProduct(payload);
          case OutboxEntityType.productRecipe:
            await _pushProductRecipe(id!);
          case OutboxEntityType.bankAccount:
            await _pushBankAccount(id!);
          case OutboxEntityType.category:
            await _pushCategory(id!);
          case OutboxEntityType.customerPointLedger:
            await _pushCustomerPointLedger(id!);
          case OutboxEntityType.companySetting:
            await _pushCompanySetting(id!);
          case OutboxEntityType.usageCounter:
            await _pushUsageCounter(payload);
          case OutboxEntityType.heldOrder:
            // Local-only; no server push needed.
            break;
          case OutboxEntityType.shiftClosing:
            // Local-only; no server push needed.
            break;
          case OutboxEntityType.transactionItem:
            // Children of a transaction; rides on parent push.
            break;
        }

        await outboxDao.markDone(item.id);
        pushed++;
      } catch (e, st) {
        _log.w('[Sync] push failed for ${item.id}', error: e, stackTrace: st);
        await outboxDao.markFailed(
          item.id,
          error: e.toString(),
          nextRetry: _nextRetry(item.attemptCount + 1),
        );
        failed++;
      }
    }

    if (pushed > 0 || failed > 0) {
      _log.i('[Sync] push done — $pushed ok, $failed failed');
    }
    return PushSummary(pushed: pushed, failed: failed);
  }

  int _compareOutboxPushOrder(OutboxItemRow a, OutboxItemRow b) {
    final priority = _outboxPushPriority(a.entityType)
        .compareTo(_outboxPushPriority(b.entityType));
    if (priority != 0) return priority;
    return a.createdAt.compareTo(b.createdAt);
  }

  int _outboxPushPriority(OutboxEntityType type) => outboxPushPriority(type);

  Future<void> _pushTransaction(String txId) async {
    final sb = _sb!;
    final txDao = _ref.read(transactionDaoProvider);
    final tx = await txDao.getTransactionById(txId);
    if (tx == null) {
      throw StateError('Transaction $txId not found in local DB');
    }
    final items = await txDao.getItemsForTransaction(txId);

    if (tx.customerId != null) {
      await _pushCustomer(tx.customerId!);
    }
    if (tx.bankAccountId != null) {
      await _pushBankAccount(tx.bankAccountId!);
    }

    // Push parent header — append-only on server (ADR-0001).
    await sb
        .from('transactions')
        .upsert(tx.toSupabaseJson(), ignoreDuplicates: true);

    if (items.isNotEmpty) {
      await sb.from('transaction_items').upsert(
            items.map((i) => i.toSupabaseJson()).toList(),
            ignoreDuplicates: true,
          );

      // FEAT-001 — push modifier snapshots for these items.
      final itemIds = items.map((i) => i.id).toList();
      final snapshots = await (_db.select(_db.transactionItemOptions)
            ..where((s) => s.transactionItemId.isIn(itemIds)))
          .get();
      if (snapshots.isNotEmpty) {
        await sb.from('transaction_item_options').upsert(
              snapshots.map((s) => s.toSupabaseJson()).toList(),
              ignoreDuplicates: true,
            );
      }
    }

    // Push related inventory_movements (reference_id = txId)
    final movements = await (_db.select(_db.inventoryMovements)
          ..where((m) => m.referenceId.equals(txId)))
        .get();
    if (movements.isNotEmpty) {
      await sb.from('inventory_movements').upsert(
            movements.map((m) => m.toSupabaseJson()).toList(),
            ignoreDuplicates: true,
          );
    }

    final pointRows = await (_db.select(_db.customerPointLedgers)
          ..where((l) => l.transactionId.equals(txId)))
        .get();
    if (pointRows.isNotEmpty) {
      await sb.from('customer_point_ledger').upsert(
            pointRows.map((l) => l.toSupabaseJson()).toList(),
            ignoreDuplicates: true,
          );
    }
  }

  Future<void> _pushCustomer(String customerId) async {
    final sb = _sb!;
    final dao = _ref.read(customerDaoProvider);
    final c = await dao.getById(customerId);
    if (c == null) {
      throw StateError('Customer $customerId not found in local DB');
    }
    // Customers use LWW — let upsert update existing rows.
    await sb.from('customers').upsert(c.toSupabaseJson());
  }

  Future<void> _pushCustomerPointLedger(String id) async {
    final sb = _sb!;
    final row = await (_db.select(_db.customerPointLedgers)
          ..where((l) => l.id.equals(id)))
        .getSingleOrNull();
    if (row == null) {
      throw StateError('CustomerPointLedger $id not found in local DB');
    }
    await _pushCustomer(row.customerId);
    await sb.from('customer_point_ledger').upsert(
          row.toSupabaseJson(),
          ignoreDuplicates: true,
        );
  }

  Future<void> _pushBranch(String branchId) async {
    final sb = _sb!;
    final dao = _ref.read(branchDaoProvider);
    final b = await dao.getBranchById(branchId);
    if (b == null) {
      throw StateError('Branch $branchId not found in local DB');
    }
    await sb.from('branches').upsert(b.toSupabaseJson());
  }

  Future<void> _pushInventoryItem(String itemId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.inventoryItems)
          ..where((i) => i.id.equals(itemId)))
        .getSingleOrNull();
    if (row == null) {
      throw StateError('InventoryItem $itemId not found in local DB');
    }
    await sb.from('inventory_items').upsert(row.toSupabaseJson());
  }

  Future<void> _pushInventoryMovementIfStandalone(String movementId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.inventoryMovements)
          ..where((m) => m.id.equals(movementId)))
        .getSingleOrNull();
    if (row == null) return; // child of a tx already pushed via parent
    await sb
        .from('inventory_movements')
        .upsert(row.toSupabaseJson(), ignoreDuplicates: true);
  }

  Future<void> _pushAppUser(String userId) async {
    final sb = _sb!;
    final dao = _ref.read(branchDaoProvider);
    final u = await dao.getUserById(userId);
    if (u == null) {
      throw StateError('AppUser $userId not found in local DB');
    }
    await sb.from('app_users').upsert(u.toSupabaseJson());
  }

  Future<void> _pushUserBranchAccess(Map<String, dynamic> payload) async {
    final sb = _sb!;
    final userId = payload['user_id'] as String;
    final branchId = payload['branch_id'] as String;
    final action = payload['action'] as String? ?? 'upsert';
    if (action == 'delete') {
      await sb
          .from('user_branch_access')
          .delete()
          .eq('user_id', userId)
          .eq('branch_id', branchId);
      return;
    }
    final q = _db.select(_db.userBranchAccesses)
      ..where((a) => a.userId.equals(userId))
      ..where((a) => a.branchId.equals(branchId));
    final row = await q.getSingleOrNull();
    if (row == null) return;
    await sb.from('user_branch_access').upsert(row.toSupabaseJson());
  }

  Future<void> _pushPendingInvitation(String invitationId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.pendingInvitations)
          ..where((i) => i.id.equals(invitationId)))
        .getSingleOrNull();
    if (row == null) {
      // Deleted locally (likely claimed) — propagate delete to server.
      await sb.from('pending_invitations').delete().eq('id', invitationId);
      return;
    }
    await sb.from('pending_invitations').upsert(row.toSupabaseJson());
  }

  Future<void> _pushOptionGroup(String groupId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.optionGroups)
          ..where((g) => g.id.equals(groupId)))
        .getSingleOrNull();
    if (row == null) {
      await sb.from('option_groups').delete().eq('id', groupId);
      return;
    }
    await sb.from('option_groups').upsert(row.toSupabaseJson());
  }

  Future<void> _pushOption(String optionId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.menuOptions)
          ..where((o) => o.id.equals(optionId)))
        .getSingleOrNull();
    if (row == null) {
      await sb.from('options').delete().eq('id', optionId);
      return;
    }
    await sb.from('options').upsert(row.toSupabaseJson());
  }

  Future<void> _pushProductOptionGroup(Map<String, dynamic> payload) async {
    final sb = _sb!;
    final productId = payload['product_id'] as String;
    final groupId = payload['option_group_id'] as String;
    final action = payload['action'] as String? ?? 'upsert';
    if (action == 'delete') {
      await sb
          .from('product_option_groups')
          .delete()
          .eq('product_id', productId)
          .eq('option_group_id', groupId);
      return;
    }
    // organization_id is derived from the local product row (the junction
    // carries no org column locally; server requires it for RLS).
    final product = await (_db.select(_db.products)
          ..where((p) => p.id.equals(productId)))
        .getSingleOrNull();
    await sb.from('product_option_groups').upsert({
      'product_id': productId,
      'option_group_id': groupId,
      'organization_id': product?.organizationId,
    });
  }

  Future<void> _pushReceiptSetting(String id) async {
    final sb = _sb!;
    final row = await (_db.select(_db.receiptSettings)
          ..where((s) => s.id.equals(id)))
        .getSingleOrNull();
    if (row == null) {
      await sb.from('receipt_settings').delete().eq('id', id);
      return;
    }
    await sb.from('receipt_settings').upsert(row.toSupabaseJson());
  }

  // ── Opsi C — seed catalog push ────────────────────────────────────────────

  Future<void> _pushProduct(String productId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.products)
          ..where((p) => p.id.equals(productId)))
        .getSingleOrNull();
    if (row == null) {
      throw StateError('Product $productId not found in local DB');
    }
    await sb.from('products').upsert(row.toSupabaseJson());
  }

  Future<void> _pushBranchProduct(Map<String, dynamic> payload) async {
    final sb = _sb!;
    final productId = payload['product_id'] as String;
    final branchId = payload['branch_id'] as String;
    final q = _db.select(_db.branchProducts)
      ..where((bp) => bp.productId.equals(productId))
      ..where((bp) => bp.branchId.equals(branchId));
    final row = await q.getSingleOrNull();
    if (row == null) {
      throw StateError(
        'BranchProduct ($productId,$branchId) not found in local DB',
      );
    }
    await sb.from('branch_products').upsert(
          row.toSupabaseJson(),
          onConflict: 'product_id,branch_id',
        );
  }

  /// FEAT-015 — global bank accounts. Owner-write, all-read (handled by
  /// Supabase RLS). Local-delete propagates as server DELETE so removing
  /// a rekening cleans up cross-device.
  Future<void> _pushBankAccount(String id) async {
    final sb = _sb!;
    final row = await _ref.read(bankAccountDaoProvider).getById(id);
    if (row == null) {
      await sb.from('bank_accounts').delete().eq('id', id);
      return;
    }
    await sb.from('bank_accounts').upsert(row.toSupabaseJson());
  }

  /// Tier 1 — kategori registry. Owner-write (RLS), all-read. Local-delete
  /// (row sudah hilang) → propagate sebagai DELETE di server supaya
  /// device lain ikut bersih.
  Future<void> _pushCategory(String id) async {
    final sb = _sb!;
    final row = await _ref.read(categoryDaoProvider).getById(id);
    if (row == null) {
      await sb.from('categories').delete().eq('id', id);
      return;
    }
    await sb.from('categories').upsert(row.toSupabaseJson());
  }

  Future<void> _pushCompanySetting(String id) async {
    final sb = _sb!;
    final row = await _ref.read(companySettingsDaoProvider).get();
    if (row == null || row.id != id) {
      await sb.from('company_settings').delete().eq('id', id);
      return;
    }
    await sb.from('company_settings').upsert(row.toSupabaseJson());
  }

  Future<void> _pushProductRecipe(String recipeId) async {
    final sb = _sb!;
    final row = await (_db.select(_db.productRecipes)
          ..where((r) => r.id.equals(recipeId)))
        .getSingleOrNull();
    if (row == null) {
      // Business rule: local recipe deletion must propagate as server DELETE
      // so removed ingredients don't reappear on other devices or next pull.
      await sb.from('product_recipes').delete().eq('id', recipeId);
      return;
    }
    await sb.from('product_recipes').upsert(row.toSupabaseJson());
  }

  Future<void> _pushUsageCounter(Map<String, dynamic> payload) async {
    final sb = _sb!;
    final orgId = payload['organization_id'] as String;
    final periodStart = payload['period_start'] as String;
    final periodEnd = payload['period_end'] as String;
    final row = await _ref
        .read(usageCounterDaoProvider)
        .getForPeriod(orgId, DateTime.parse(periodStart), DateTime.parse(periodEnd));
    if (row == null) {
      await sb
          .from('usage_counters')
          .delete()
          .eq('organization_id', orgId)
          .eq('period_start', periodStart)
          .eq('period_end', periodEnd);
      return;
    }
    await sb.from('usage_counters').upsert(row.toSupabaseJson());
  }

  /// Exponential backoff: 1s, 5s, 30s, 5m, 30m, then plateau (master prompt §9.4).
  DateTime _nextRetry(int attemptCount) {
    const delaysSec = [1, 5, 30, 300, 1800];
    final idx = (attemptCount - 1).clamp(0, delaysSec.length - 1);
    return DateTime.now().add(Duration(seconds: delaysSec[idx]));
  }
}

/// Deterministic push ordering for outbox items (lower number pushes first).
///
/// Business rule: parent catalog/inventory entities (`category`, `optionGroup`,
/// `inventoryItem`, then `product` / `optionItem`) MUST have strictly lower
/// priority numbers than child/junction tables (`branchProduct`,
/// `productOptionGroup`, `productRecipe`, `receiptSetting`) so Postgres FK
/// constraints never fail when parent and child rows are enqueued within the
/// same millisecond.
int outboxPushPriority(OutboxEntityType type) {
  switch (type) {
    case OutboxEntityType.appUser:
    case OutboxEntityType.branch:
    case OutboxEntityType.userBranchAccess:
    case OutboxEntityType.pendingInvitation:
      return 10;
    case OutboxEntityType.customer:
    case OutboxEntityType.bankAccount:
      return 20;
    case OutboxEntityType.category:
    case OutboxEntityType.optionGroup:
    case OutboxEntityType.inventoryItem:
      return 25;
    case OutboxEntityType.product:
    case OutboxEntityType.optionItem:
      return 28;
    case OutboxEntityType.branchProduct:
    case OutboxEntityType.productOptionGroup:
    case OutboxEntityType.productRecipe:
    case OutboxEntityType.receiptSetting:
      return 32;
    case OutboxEntityType.transaction:
      return 40;
    case OutboxEntityType.customerPointLedger:
    case OutboxEntityType.companySetting:
      return 45;
    case OutboxEntityType.transactionItem:
    case OutboxEntityType.inventoryMovement:
      return 50;
    case OutboxEntityType.heldOrder:
    case OutboxEntityType.shiftClosing:
      return 60;
    case OutboxEntityType.usageCounter:
      return 70;
  }
}

final syncRepositoryProvider = Provider<SyncRepository>(
  SyncRepository.new,
);
