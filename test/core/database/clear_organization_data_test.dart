import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/database/app_database.dart';
import 'package:kopiyantea_pos/core/domain/enums.dart';

import '../../helpers/test_db.dart';

void main() {
  late AppDatabase db;
  final now = DateTime(2026, 9, 25, 10, 0);

  setUp(() {
    db = AppDatabase.memory();
  });

  tearDown(() => db.close());

  Future<int> count(String table) async {
    final row = await db
        .customSelect('SELECT COUNT(*) AS c FROM $table')
        .getSingle();
    return row.read<int>('c');
  }

  Future<void> seedOrgExtras() async {
    await db.into(db.organizations).insert(OrganizationsCompanion.insert(
          id: 'org-1',
          name: 'Org Tes',
          createdAt: now,
          updatedAt: now,
        ));
    await db.into(db.organizationMembers).insert(
          OrganizationMembersCompanion.insert(
            organizationId: 'org-1',
            userId: TestIds.user,
            role: OrganizationMemberRole.owner,
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.subscriptionPlans).insert(
          SubscriptionPlansCompanion.insert(
            code: SubscriptionPlanCode.free,
            name: 'Free',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.organizationSubscriptions).insert(
          OrganizationSubscriptionsCompanion.insert(
            organizationId: 'org-1',
            planCode: 'free',
            status: SubscriptionStatus.trialing,
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.outboxItems).insert(OutboxItemsCompanion.insert(
          id: 'outbox-keep',
          entityType: OutboxEntityType.transaction,
          payload: '{"id":"outbox-keep"}',
          createdAt: now,
        ));
    await db.customStatement(
      'INSERT OR IGNORE INTO company_settings '
      '(id, receipt_logo_url, show_receipt_logo, receipt_logo_position, updated_at) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        'global',
        null,
        0,
        'top',
        now.toIso8601String(),
      ],
    );
  }

  test('clearOrganizationData clears org data but retains globals', () async {
    await seedMinimal(db);
    await seedOrgExtras();

    await db.clearOrganizationData();

    expect(await count('user_branch_accesses'), 0);
    expect(await count('branches'), 0);
    expect(await count('products'), 0);
    expect(await count('organizations'), 0);
    expect(await count('app_users'), 1);
    expect(await count('subscription_plans'), 1);
    expect(await count('outbox_items'), 1);
    expect(await count('company_settings'), 0);
  });

  test(
      'clearOrganizationData clears transactions, items, options, movements, '
      'held orders, and shift closings without FK failure', () async {
    await seedMinimal(db);
    await seedOrgExtras();

    await db.into(db.customers).insert(
          CustomersCompanion.insert(
            id: 'cust-1',
            name: 'Pelanggan Tes',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.transactions).insert(
          TransactionsCompanion.insert(
            id: 'tx-1',
            branchId: TestIds.branch,
            cashierId: TestIds.user,
            customerId: const Value('cust-1'),
            subtotal: 25000,
            total: 27500,
            taxPercentageSnapshot: 10,
            taxLabelSnapshot: 'PB1',
            taxInclusiveSnapshot: false,
            paymentMethod: PaymentMethod.cash,
            status: TransactionStatus.completed,
            clientCreatedAt: now,
          ),
        );
    await db.into(db.transactionItems).insert(
          TransactionItemsCompanion.insert(
            id: 'tx-item-1',
            transactionId: 'tx-1',
            productId: TestIds.product,
            nameSnapshot: 'Latte',
            priceSnapshot: 25000,
            quantity: 1,
            subtotal: 25000,
          ),
        );
    await db.into(db.transactionItemOptions).insert(
          TransactionItemOptionsCompanion.insert(
            id: 'tx-item-opt-1',
            transactionItemId: 'tx-item-1',
            optionGroupNameSnapshot: 'Size',
            optionNameSnapshot: 'Large',
            priceDeltaSnapshot: 5000,
          ),
        );
    await db.into(db.customerPointLedgers).insert(
          CustomerPointLedgersCompanion.insert(
            id: 'cpl-1',
            customerId: 'cust-1',
            transactionId: const Value('tx-1'),
            pointsDelta: 10,
            reason: 'checkout_earn',
            createdAt: now,
          ),
        );
    await db.into(db.inventoryMovements).insert(
          InventoryMovementsCompanion.insert(
            id: 'mov-1',
            inventoryItemId: TestIds.inventoryItem,
            branchId: TestIds.branch,
            movementType: MovementType.sale,
            deltaSigned: -50,
            createdAt: now,
          ),
        );
    await db.into(db.heldOrders).insert(
          HeldOrdersCompanion.insert(
            id: 'held-1',
            branchId: TestIds.branch,
            label: 'Meja 1',
            payloadJson: '{"items":[]}',
            createdAt: now,
          ),
        );
    await db.into(db.shiftClosings).insert(
          ShiftClosingsCompanion.insert(
            id: 'shift-1',
            branchId: TestIds.branch,
            expectedCash: 27500,
            countedCash: 27500,
            variance: 0,
            closedAt: now,
          ),
        );

    await db.clearOrganizationData();

    expect(await count('transaction_item_options'), 0);
    expect(await count('transaction_items'), 0);
    expect(await count('customer_point_ledgers'), 0);
    expect(await count('inventory_movements'), 0);
    expect(await count('held_orders'), 0);
    expect(await count('shift_closings'), 0);
    expect(await count('transactions'), 0);
    expect(await count('customers'), 0);
    expect(await count('branches'), 0);
    expect(await count('company_settings'), 0);
    expect(await count('app_users'), 1);
    expect(await count('subscription_plans'), 1);
    expect(await count('outbox_items'), 1);
  });

  test('clearOrganizationData is idempotent on empty db', () async {
    await db.clearOrganizationData();
    await db.clearOrganizationData();

    expect(await count('branches'), 0);
    expect(await count('organizations'), 0);
  });

  test('clearOrganizationData survives legacy db missing usage_counters',
      () async {
    await seedMinimal(db);
    await db.customStatement('DROP TABLE IF EXISTS usage_counters');

    await db.clearOrganizationData();

    expect(await count('user_branch_accesses'), 0);
    expect(await count('branches'), 0);
    expect(await count('usage_counters'), 0);
  });
}
