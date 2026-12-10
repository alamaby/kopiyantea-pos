import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/database/app_database.dart';
import 'package:kopiyantea_pos/core/domain/enums.dart';
import 'package:kopiyantea_pos/core/sync/sync_repository.dart';

void main() {
  late AppDatabase db;
  final now = DateTime.utc(2026, 12, 10, 10);

  Map<String, dynamic> buildTxJson({
    required String id,
    required String branchId,
    required String cashierId,
    String? cashierNameSnapshot,
  }) =>
      {
        'id': id,
        'transaction_number': '2612101000-001',
        'branch_id': branchId,
        'cashier_id': cashierId,
        'cashier_name_snapshot': cashierNameSnapshot,
        'customer_id': null,
        'subtotal': 25000.0,
        'discount_amount': 0.0,
        'tax_amount': 2500.0,
        'total': 27500.0,
        'tax_percentage_snapshot': 10.0,
        'tax_label_snapshot': 'PB1',
        'tax_inclusive_snapshot': false,
        'payment_method': 'cash',
        'payment_received': 30000.0,
        'payment_change': 2500.0,
        'status': 'completed',
        'voided_by_transaction_id': null,
        'void_reason': null,
        'bank_account_id': null,
        'bank_account_snapshot': null,
        'client_created_at': now.toIso8601String(),
        'server_received_at': now.toIso8601String(),
      };

  Future<void> seedBranchAndOwner() async {
    await db.into(db.branches).insert(
          BranchesCompanion.insert(
            id: 'branch-1',
            name: 'Cabang Utama',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.appUsers).insert(
          AppUsersCompanion.insert(
            id: 'owner-1',
            fullName: 'Owner Satu',
            globalRole: GlobalRole.owner,
            createdAt: now,
            updatedAt: now,
          ),
        );
  }

  setUp(() async {
    db = AppDatabase.memory();
    final pragma = await db.customSelect('PRAGMA foreign_keys').getSingle();
    expect(pragma.read<int>('foreign_keys'), 1);
  });

  tearDown(() => db.close());

  test('1. Multi-cashier teammate pull hydrates missing cashier before upsert',
      () async {
    await seedBranchAndOwner();

    final requestedIds = <List<String>>[];
    final txList = [
      buildTxJson(
        id: 'tx-1',
        branchId: 'branch-1',
        cashierId: 'cashier-2',
        cashierNameSnapshot: 'Andi Kasir',
      ),
      buildTxJson(
        id: 'tx-2',
        branchId: 'branch-1',
        cashierId: 'cashier-2',
        cashierNameSnapshot: 'Andi Kasir',
      ),
    ];

    final result = await upsertPulledTransactions(
      db: db,
      txList: txList,
      fetchUsersByIds: (ids) async {
        requestedIds.add(ids);
        return [
          {
            'id': 'cashier-2',
            'full_name': 'Andi Kasir',
            'global_role': 'cashier',
            'email': 'andi@kopiyantea.id',
            'is_active': true,
            'failed_login_count': 0,
            'locked_until': null,
            'created_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          },
        ];
      },
    );

    expect(result.errors, 0);
    expect(result.upserted, 2);
    expect(result.upsertedTxIds, ['tx-1', 'tx-2']);
    expect(requestedIds, [
      ['cashier-2'],
    ]);

    final cashier = await (db.select(db.appUsers)
          ..where((u) => u.id.equals('cashier-2')))
        .getSingleOrNull();
    expect(cashier, isNotNull);
    expect(cashier!.fullName, 'Andi Kasir');
    expect(cashier.isActive, isTrue);

    final storedTxs = await db.select(db.transactions).get();
    expect(storedTxs.map((t) => t.id), containsAll(['tx-1', 'tx-2']));
  });

  test('2. Former-staff fallback creates inactive placeholder when RLS hides user',
      () async {
    await seedBranchAndOwner();

    final txList = [
      buildTxJson(
        id: 'tx-former-1',
        branchId: 'branch-1',
        cashierId: 'ex-cashier-9',
        cashierNameSnapshot: 'Budi (Resigned)',
      ),
    ];

    final result = await upsertPulledTransactions(
      db: db,
      txList: txList,
      fetchUsersByIds: (_) async => [],
    );

    expect(result.errors, 0);
    expect(result.upserted, 1);
    expect(result.upsertedTxIds, ['tx-former-1']);

    final placeholder = await (db.select(db.appUsers)
          ..where((u) => u.id.equals('ex-cashier-9')))
        .getSingleOrNull();
    expect(placeholder, isNotNull);
    expect(placeholder!.fullName, 'Budi (Resigned)');
    expect(placeholder.isActive, isFalse);

    final storedTx = await (db.select(db.transactions)
          ..where((t) => t.id.equals('tx-former-1')))
        .getSingleOrNull();
    expect(storedTx, isNotNull);
    expect(storedTx!.cashierId, 'ex-cashier-9');
  });

  test('3. Never overwrites existing local user or calls fetchUsersByIds for it',
      () async {
    await seedBranchAndOwner();
    await db.into(db.appUsers).insert(
          AppUsersCompanion.insert(
            id: 'cashier-1',
            fullName: 'Siti',
            globalRole: GlobalRole.cashier,
            isActive: const Value(true),
            createdAt: now,
            updatedAt: now,
          ),
        );

    var fetchCalled = false;
    final txList = [
      buildTxJson(
        id: 'tx-siti-1',
        branchId: 'branch-1',
        cashierId: 'cashier-1',
        cashierNameSnapshot: 'Siti Snapshot Lain',
      ),
    ];

    final result = await upsertPulledTransactions(
      db: db,
      txList: txList,
      fetchUsersByIds: (ids) async {
        fetchCalled = true;
        return [];
      },
    );

    expect(fetchCalled, isFalse);
    expect(result.errors, 0);
    expect(result.upsertedTxIds, ['tx-siti-1']);

    final siti = await (db.select(db.appUsers)
          ..where((u) => u.id.equals('cashier-1')))
        .getSingle();
    expect(siti.fullName, 'Siti');
    expect(siti.isActive, isTrue);
  });

  test('4. Per-row error isolation lets valid transactions land despite FK error',
      () async {
    await seedBranchAndOwner();

    final txList = [
      buildTxJson(
        id: 'bad-branch-tx',
        branchId: 'unknown-branch-999',
        cashierId: 'owner-1',
        cashierNameSnapshot: 'Owner Satu',
      ),
      buildTxJson(
        id: 'valid-tx',
        branchId: 'branch-1',
        cashierId: 'owner-1',
        cashierNameSnapshot: 'Owner Satu',
      ),
    ];

    final result = await upsertPulledTransactions(
      db: db,
      txList: txList,
      fetchUsersByIds: (_) async => [],
    );

    expect(result.errors, 1);
    expect(result.upserted, 1);
    expect(result.upsertedTxIds, ['valid-tx']);

    final storedTxs = await db.select(db.transactions).get();
    expect(storedTxs.map((t) => t.id).toList(), ['valid-tx']);
  });
}
