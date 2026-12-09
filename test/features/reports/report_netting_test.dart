import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter/material.dart' show DateTimeRange;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/database/app_database.dart';
import 'package:kopiyantea_pos/core/database/daos/transaction_dao.dart';
import 'package:kopiyantea_pos/core/database/database_provider.dart';
import 'package:kopiyantea_pos/core/domain/enums.dart';
import 'package:kopiyantea_pos/features/reports/report_providers.dart';
import 'package:kopiyantea_pos/features/reports/today_badge_provider.dart';

import '../../helpers/test_db.dart';

void main() {
  group('buildReport void netting', () {
    final range = DateTimeRange(
      start: DateTime(2026, 5, 20),
      end: DateTime(2026, 5, 20, 23, 59, 59, 999),
    );
    const bcaSnapshot = 'BCA 1234567890 - Kopi Yantea';

    TransactionRow makeTx({
      required String id,
      required PaymentMethod paymentMethod,
      required double total,
      required TransactionStatus status,
      String? bankAccountId,
      String? bankAccountSnapshot,
      String? voidedByTransactionId,
    }) {
      return TransactionRow(
        id: id,
        branchId: TestIds.branch,
        cashierId: TestIds.user,
        subtotal: total,
        discountAmount: 0,
        taxAmount: 0,
        total: total,
        taxPercentageSnapshot: 0,
        taxLabelSnapshot: 'PB1',
        taxInclusiveSnapshot: false,
        paymentMethod: paymentMethod,
        status: status,
        voidedByTransactionId: voidedByTransactionId,
        bankAccountId: bankAccountId,
        bankAccountSnapshot: bankAccountSnapshot,
        clientCreatedAt: DateTime(2026, 5, 20, 10),
      );
    }

    TransactionItemRow makeItem({
      required String id,
      required String txId,
      required String productId,
      required String name,
      required double price,
      required double quantity,
      required double subtotal,
    }) {
      return TransactionItemRow(
        id: id,
        transactionId: txId,
        productId: productId,
        nameSnapshot: name,
        priceSnapshot: price,
        quantity: quantity,
        subtotal: subtotal,
      );
    }

    test(
      'nets a voided Transfer sale against completed sales and drops zeroed '
      'payment, bank account, and product buckets',
      () {
        final transferSale = makeTx(
          id: 'tx-transfer',
          paymentMethod: PaymentMethod.transfer,
          total: 50000,
          status: TransactionStatus.completed,
          bankAccountId: 'bank-bca',
          bankAccountSnapshot: bcaSnapshot,
        );
        final cashSale = makeTx(
          id: 'tx-cash',
          paymentMethod: PaymentMethod.cash,
          total: 30000,
          status: TransactionStatus.completed,
        );
        final transferVoid = makeTx(
          id: 'tx-transfer-void',
          paymentMethod: PaymentMethod.transfer,
          total: -50000,
          status: TransactionStatus.voided,
          bankAccountId: 'bank-bca',
          bankAccountSnapshot: bcaSnapshot,
          voidedByTransactionId: 'tx-transfer',
        );

        final items = [
          makeItem(
            id: 'it-1',
            txId: 'tx-transfer',
            productId: 'p-matcha',
            name: 'Matcha Latte',
            price: 25000,
            quantity: 2,
            subtotal: 50000,
          ),
          makeItem(
            id: 'it-2',
            txId: 'tx-cash',
            productId: 'p-americano',
            name: 'Americano',
            price: 30000,
            quantity: 1,
            subtotal: 30000,
          ),
          makeItem(
            id: 'it-3',
            txId: 'tx-transfer-void',
            productId: 'p-matcha',
            name: 'Matcha Latte',
            price: 25000,
            quantity: -2,
            subtotal: -50000,
          ),
        ];

        final report = buildReport(
          preset: DatePreset.today,
          range: range,
          transactions: [transferSale, cashSale, transferVoid],
          items: items,
        );

        expect(report.transactionCount, 1);
        expect(report.totalRevenue, cashSale.total);
        expect(report.byPayment.containsKey(PaymentMethod.transfer), isFalse);
        expect(report.byPayment[PaymentMethod.cash]?.count, 1);
        expect(report.byPayment[PaymentMethod.cash]?.revenue, cashSale.total);
        expect(report.byBankAccount, isEmpty);
        expect(report.topItems, hasLength(1));
        expect(report.topItems.single.productId, 'p-americano');
        expect(report.topItems.single.totalQty, 1);
        expect(report.topItems.single.totalRevenue, 30000);
      },
    );

    test(
      'cross-midnight void clamps transaction counts at 0 while preserving '
      'negative revenue',
      () {
        const refundAmount = 45000.0;
        final orphanVoid = makeTx(
          id: 'tx-void-cross-midnight',
          paymentMethod: PaymentMethod.qris,
          total: -refundAmount,
          status: TransactionStatus.voided,
          voidedByTransactionId: 'tx-yesterday',
        );

        final report = buildReport(
          preset: DatePreset.today,
          range: range,
          transactions: [orphanVoid],
          items: [
            makeItem(
              id: 'it-void-1',
              txId: 'tx-void-cross-midnight',
              productId: 'p-latte',
              name: 'Latte',
              price: 45000,
              quantity: -1,
              subtotal: -refundAmount,
            ),
          ],
        );

        expect(report.transactionCount, 0);
        expect(report.totalRevenue, -refundAmount);
        expect(report.byPayment[PaymentMethod.qris]?.count, 0);
        expect(report.byPayment[PaymentMethod.qris]?.revenue, -refundAmount);
        expect(report.topItems, isEmpty);
      },
    );
  });

  group('in-memory Drift void netting', () {
    late AppDatabase db;
    late TransactionDao txDao;

    setUp(() async {
      db = AppDatabase.memory();
      txDao = TransactionDao(db);
      await seedMinimal(db);

      final now = DateTime(2026, 5, 20, 10);
      await db.into(db.products).insert(
            ProductsCompanion.insert(
              id: 'p2',
              name: 'Americano',
              basePrice: 20000,
              createdAt: now,
              updatedAt: now,
            ),
          );
      await db.into(db.branchProducts).insert(
            BranchProductsCompanion.insert(
              productId: 'p2',
              branchId: TestIds.branch,
            ),
          );
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> insertTxWithItem({
      required String txId,
      required String itemId,
      required String productId,
      required String productName,
      required double price,
      required double quantity,
      required TransactionStatus status,
      required DateTime createdAt,
      String? voidedByTxId,
    }) async {
      final subtotal = price * quantity;
      await db.into(db.transactions).insert(
            TransactionsCompanion.insert(
              id: txId,
              branchId: TestIds.branch,
              cashierId: TestIds.user,
              subtotal: subtotal,
              total: subtotal,
              taxPercentageSnapshot: 0,
              taxLabelSnapshot: 'PB1',
              taxInclusiveSnapshot: false,
              paymentMethod: PaymentMethod.cash,
              status: status,
              voidedByTransactionId: Value(voidedByTxId),
              clientCreatedAt: createdAt,
            ),
          );
      await db.into(db.transactionItems).insert(
            TransactionItemsCompanion.insert(
              id: itemId,
              transactionId: txId,
              productId: productId,
              nameSnapshot: productName,
              priceSnapshot: price,
              quantity: quantity,
              subtotal: subtotal,
            ),
          );
    }

    test(
      'watchSoldQuantityByProductInRange omits fully refunded products and '
      'nets partially/separately voided quantities',
      () async {
        final start = DateTime(2026, 5, 20);
        final end = DateTime(2026, 5, 20, 23, 59, 59, 999);
        final ts = DateTime(2026, 5, 20, 12);

        // Product 1: completed qty 3 + void qty -3 -> net 0 -> omitted
        await insertTxWithItem(
          txId: 'tx-p1-sale',
          itemId: 'it-p1-sale',
          productId: TestIds.product,
          productName: 'Latte',
          price: 25000,
          quantity: 3,
          status: TransactionStatus.completed,
          createdAt: ts,
        );
        await insertTxWithItem(
          txId: 'tx-p1-void',
          itemId: 'it-p1-void',
          productId: TestIds.product,
          productName: 'Latte',
          price: 25000,
          quantity: -3,
          status: TransactionStatus.voided,
          createdAt: ts.add(const Duration(minutes: 5)),
          voidedByTxId: 'tx-p1-sale',
        );

        // Product 2: completed qty 5 + separate void qty -2 -> net 3.0
        await insertTxWithItem(
          txId: 'tx-p2-sale',
          itemId: 'it-p2-sale',
          productId: 'p2',
          productName: 'Americano',
          price: 20000,
          quantity: 5,
          status: TransactionStatus.completed,
          createdAt: ts,
        );
        await insertTxWithItem(
          txId: 'tx-p2-void',
          itemId: 'it-p2-void',
          productId: 'p2',
          productName: 'Americano',
          price: 20000,
          quantity: -2,
          status: TransactionStatus.voided,
          createdAt: ts.add(const Duration(minutes: 5)),
          voidedByTxId: 'tx-p2-other',
        );

        final soldByProduct = await txDao
            .watchSoldQuantityByProductInRange(
              branchId: TestIds.branch,
              start: start,
              end: end,
            )
            .first;

        expect(soldByProduct.containsKey(TestIds.product), isFalse);
        expect(soldByProduct['p2'], 3.0);
      },
    );

    test(
      'todayBadgeStatsProvider nets completed sales and void rows reactively',
      () async {
        final now = DateTime.now();
        final todayNoon = DateTime(now.year, now.month, now.day, 12);

        // Seed 2 completed sales + 1 void of the first sale today
        await insertTxWithItem(
          txId: 'tx-today-1',
          itemId: 'it-today-1',
          productId: TestIds.product,
          productName: 'Latte',
          price: 25000,
          quantity: 2,
          status: TransactionStatus.completed,
          createdAt: todayNoon,
        );
        await insertTxWithItem(
          txId: 'tx-today-2',
          itemId: 'it-today-2',
          productId: 'p2',
          productName: 'Americano',
          price: 20000,
          quantity: 1,
          status: TransactionStatus.completed,
          createdAt: todayNoon.add(const Duration(minutes: 1)),
        );
        await insertTxWithItem(
          txId: 'tx-today-1-void',
          itemId: 'it-today-1-void',
          productId: TestIds.product,
          productName: 'Latte',
          price: 25000,
          quantity: -2,
          status: TransactionStatus.voided,
          createdAt: todayNoon.add(const Duration(minutes: 2)),
          voidedByTxId: 'tx-today-1',
        );

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
          ],
        );
        addTearDown(container.dispose);

        final stats = await container.read(
          todayBadgeStatsProvider(TestIds.branch).future,
        );

        expect(stats.transactionCount, 1);
        expect(stats.totalRevenue, 20000.0);
      },
    );
  });
}
