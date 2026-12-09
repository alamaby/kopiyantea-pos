import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/database/app_database.dart';
import 'package:kopiyantea_pos/core/database/database_provider.dart';
import 'package:kopiyantea_pos/core/domain/enums.dart';
import 'package:kopiyantea_pos/core/utils/result.dart';
import 'package:kopiyantea_pos/features/auth/auth_provider.dart';
import 'package:kopiyantea_pos/features/transactions/void_transaction_use_case.dart';

import '../../helpers/test_db.dart';

void main() {
  late AppDatabase db;
  late ProviderContainer container;
  late VoidTransactionUseCase useCase;

  const originalTxId = '01950000-0000-7000-8000-000000000001';
  const bankAccountId = 'bank-bca-1';
  const bankAccountSnapshot = 'BCA 1234567890 - Kopi Yantea';

  setUp(() async {
    db = AppDatabase.memory();
    await seedMinimal(db, cachedStock: 900.0);
    final actor = await (db.select(db.appUsers)
          ..where((u) => u.id.equals(TestIds.user)))
        .getSingle();

    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        currentUserProvider.overrideWithValue(actor),
      ],
    );
    useCase = container.read(voidTransactionUseCaseProvider);
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Future<void> seedCompletedTransferTx() async {
    final createdAt = DateTime(2026, 5, 20, 11);
    await db.into(db.transactions).insert(
          TransactionsCompanion.insert(
            id: originalTxId,
            branchId: TestIds.branch,
            cashierId: TestIds.user,
            subtotal: 50000.0,
            discountAmount: const Value(5000.0),
            taxAmount: const Value(4500.0),
            total: 49500.0,
            taxPercentageSnapshot: 10.0,
            taxLabelSnapshot: 'PB1',
            taxInclusiveSnapshot: false,
            paymentMethod: PaymentMethod.transfer,
            status: TransactionStatus.completed,
            bankAccountId: const Value(bankAccountId),
            bankAccountSnapshot: const Value(bankAccountSnapshot),
            clientCreatedAt: createdAt,
          ),
        );
    await db.into(db.transactionItems).insert(
          TransactionItemsCompanion.insert(
            id: 'item-orig-1',
            transactionId: originalTxId,
            productId: TestIds.product,
            nameSnapshot: 'Latte',
            priceSnapshot: 25000.0,
            quantity: 2.0,
            subtotal: 50000.0,
          ),
        );
    // Original sale deducted 100ml (2 x 50ml) from 1000ml -> 900ml cachedStock.
    await db.into(db.inventoryMovements).insert(
          InventoryMovementsCompanion.insert(
            id: 'mov-orig-1',
            inventoryItemId: TestIds.inventoryItem,
            branchId: TestIds.branch,
            movementType: MovementType.sale,
            deltaSigned: -100.0,
            referenceId: const Value(originalTxId),
            createdBy: const Value(TestIds.user),
            createdAt: createdAt,
          ),
        );
  }

  test(
    'voiding a completed Transfer sale writes negated void row, bank snapshot, '
    'negated items, reverse movements, restored cached_stock, and outbox row',
    () async {
      await seedCompletedTransferTx();

      final result = await useCase.voidTx(
        originalId: originalTxId,
        reason: 'Customer cancelled',
      );

      expect(result, isA<Ok<String, VoidError>>());
      final voidId = (result as Ok<String, VoidError>).value;

      // Compensating void transaction row
      final voidTx = await (db.select(db.transactions)
            ..where((t) => t.id.equals(voidId)))
          .getSingleOrNull();
      expect(voidTx, isNotNull);
      expect(voidTx!.status, TransactionStatus.voided);
      expect(voidTx.voidedByTransactionId, originalTxId);
      expect(voidTx.voidReason, 'Customer cancelled');
      expect(voidTx.subtotal, -50000.0);
      expect(voidTx.discountAmount, -5000.0);
      expect(voidTx.taxAmount, -4500.0);
      expect(voidTx.total, -49500.0);
      expect(voidTx.paymentMethod, PaymentMethod.transfer);
      expect(voidTx.bankAccountId, bankAccountId);
      expect(voidTx.bankAccountSnapshot, bankAccountSnapshot);

      // Negated line item with positive unit priceSnapshot
      final voidItems = await (db.select(db.transactionItems)
            ..where((i) => i.transactionId.equals(voidId)))
          .get();
      expect(voidItems, hasLength(1));
      expect(voidItems.first.productId, TestIds.product);
      expect(voidItems.first.priceSnapshot, 25000.0);
      expect(voidItems.first.quantity, -2.0);
      expect(voidItems.first.subtotal, -50000.0);

      // Reversed inventory movement (positive delta)
      final reverseMovs = await (db.select(db.inventoryMovements)
            ..where((m) => m.referenceId.equals(voidId)))
          .get();
      expect(reverseMovs, hasLength(1));
      expect(reverseMovs.first.inventoryItemId, TestIds.inventoryItem);
      expect(reverseMovs.first.movementType, MovementType.adjustment);
      expect(reverseMovs.first.deltaSigned, 100.0);

      // Restored cached_stock (900 + 100 = 1000)
      final invItem = await (db.select(db.inventoryItems)
            ..where((i) => i.id.equals(TestIds.inventoryItem)))
          .getSingle();
      expect(invItem.cachedStock, 1000.0);

      // Outbox entry enqueued for transaction sync
      final outboxRows = await db.select(db.outboxItems).get();
      expect(outboxRows, hasLength(1));
      expect(outboxRows.first.entityType, OutboxEntityType.transaction);
      expect(outboxRows.first.status, OutboxStatus.pending);
      final payload =
          jsonDecode(outboxRows.first.payload) as Map<String, dynamic>;
      expect(payload['id'], voidId);
      expect(payload['voidOf'], originalTxId);
      expect(payload['branchId'], TestIds.branch);
    },
  );

  test('voiding an already-voided transaction returns VoidError.alreadyVoided',
      () async {
    await seedCompletedTransferTx();

    final first = await useCase.voidTx(originalId: originalTxId);
    expect(first, isA<Ok<String, VoidError>>());

    final second = await useCase.voidTx(originalId: originalTxId);
    expect(second, const Err<String, VoidError>(VoidError.alreadyVoided));
  });

  test('voiding a void row returns VoidError.notVoidable', () async {
    await seedCompletedTransferTx();

    final first = await useCase.voidTx(originalId: originalTxId);
    final voidId = (first as Ok<String, VoidError>).value;

    final result = await useCase.voidTx(originalId: voidId);
    expect(result, const Err<String, VoidError>(VoidError.notVoidable));
  });
}
