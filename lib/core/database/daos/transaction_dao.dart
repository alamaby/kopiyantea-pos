import 'package:drift/drift.dart';

import '../../domain/enums.dart';
import '../app_database.dart';
import '../tables/transaction_tables.dart';

part 'transaction_dao.g.dart';

@DriftAccessor(tables: [Transactions, TransactionItems])
class TransactionDao extends DatabaseAccessor<AppDatabase>
    with _$TransactionDaoMixin {
  TransactionDao(super.db);

  /// Reactive paginated stream of transactions for a branch.
  Stream<List<TransactionRow>> watchTransactionsForBranch(
    String branchId, {
    int limit = 50,
  }) =>
      (select(transactions)
            ..where((t) => t.branchId.equals(branchId))
            ..orderBy([(t) => OrderingTerm.desc(t.clientCreatedAt)])
            ..limit(limit))
          .watch();

  Future<TransactionRow?> getTransactionById(String id) =>
      (select(transactions)..where((t) => t.id.equals(id))).getSingleOrNull();

  Stream<List<TransactionRow>> watchTransactionsForCustomer(
    String customerId, {
    int limit = 50,
  }) =>
      (select(transactions)
            ..where((t) =>
                t.customerId.equals(customerId) &
                t.status.equalsValue(TransactionStatus.completed))
            ..orderBy([(t) => OrderingTerm.desc(t.clientCreatedAt)])
            ..limit(limit))
          .watch();

  Stream<Map<String, DateTime>> watchLatestCompletedTransactionAtByCustomer() =>
      (select(transactions)
            ..where((t) =>
                t.customerId.isNotNull() &
                t.status.equalsValue(TransactionStatus.completed))
            ..orderBy([(t) => OrderingTerm.desc(t.clientCreatedAt)]))
          .watch()
          .map((rows) {
        final latest = <String, DateTime>{};
        for (final row in rows) {
          final customerId = row.customerId;
          if (customerId == null || latest.containsKey(customerId)) continue;
          latest[customerId] = row.clientCreatedAt;
        }
        return latest;
      });

  /// All completed transactions in [start..end] for the branch — used by
  /// the Reports aggregator. End is inclusive; pass end-of-day for daily reports.
  Future<List<TransactionRow>> getCompletedInRange({
    required String branchId,
    required DateTime start,
    required DateTime end,
  }) =>
      (select(transactions)
            ..where((t) =>
                t.branchId.equals(branchId) &
                t.status.equalsValue(TransactionStatus.completed) &
                t.clientCreatedAt.isBetweenValues(start, end))
            ..orderBy([(t) => OrderingTerm.asc(t.clientCreatedAt)]))
          .get();

  /// ENH-002 — reactive variant of [getCompletedInRange]. Drives the
  /// "Hari Ini" quick badge in Home/POS app bars; re-emits when a new
  /// transaction is inserted (checkout) or a void row lands.
  Stream<List<TransactionRow>> watchCompletedInRange({
    required String branchId,
    required DateTime start,
    required DateTime end,
  }) =>
      (select(transactions)
            ..where((t) =>
                t.branchId.equals(branchId) &
                t.status.equalsValue(TransactionStatus.completed) &
                t.clientCreatedAt.isBetweenValues(start, end)))
          .watch();

  /// All transactions (completed + voided) in [start..end] for the branch.
  ///
  /// Business reason: voids are append-only compensating rows carrying negated
  /// amounts while the original sale remains `completed`. Callers that report
  /// revenue/counts must read both statuses so refunds net out accurately.
  Future<List<TransactionRow>> getAllInRange({
    required String branchId,
    required DateTime start,
    required DateTime end,
  }) =>
      (select(transactions)
            ..where(
              (t) =>
                  t.branchId.equals(branchId) &
                  t.clientCreatedAt.isBetweenValues(start, end),
            )
            ..orderBy([(t) => OrderingTerm.asc(t.clientCreatedAt)]))
          .get();

  /// Reactive variant of [getAllInRange] emitting both `completed` and
  /// `voided` rows in [start..end] so live counters (e.g. Today Badge)
  /// immediately net out refunds when a compensating void row lands.
  Stream<List<TransactionRow>> watchAllInRange({
    required String branchId,
    required DateTime start,
    required DateTime end,
  }) =>
      (select(transactions)
            ..where(
              (t) =>
                  t.branchId.equals(branchId) &
                  t.clientCreatedAt.isBetweenValues(start, end),
            )
            ..orderBy([(t) => OrderingTerm.asc(t.clientCreatedAt)]))
          .watch();

  /// Aggregate net sold quantity by product for recommendation sorting.
  ///
  /// Business reason: includes both `completed` and `voided` rows because
  /// compensating void items carry negative quantities (`quantity < 0`).
  /// Summing all rows nets out refunded units so cancelled orders do not
  /// inflate top-seller rankings; products netted to `<= 0` are dropped.
  Stream<Map<String, double>> watchSoldQuantityByProductInRange({
    required String branchId,
    required DateTime start,
    required DateTime end,
  }) {
    final query = select(transactions).join([
      innerJoin(
        transactionItems,
        transactionItems.transactionId.equalsExp(transactions.id),
      ),
    ])
      ..where(transactions.branchId.equals(branchId))
      ..where(transactions.clientCreatedAt.isBetweenValues(start, end));

    return query.watch().map((rows) {
      final result = <String, double>{};
      for (final row in rows) {
        final item = row.readTable(transactionItems);
        result[item.productId] = (result[item.productId] ?? 0) + item.quantity;
      }
      result.removeWhere((_, qty) => qty <= 0);
      return result;
    });
  }

  /// Fetches items for a batch of transaction ids — used by the Reports
  /// aggregator to compute top sellers without a join.
  Future<List<TransactionItemRow>> getItemsForTransactionIds(
    List<String> txIds,
  ) {
    if (txIds.isEmpty) return Future.value(const []);
    return (select(transactionItems)
          ..where((ti) => ti.transactionId.isIn(txIds)))
        .get();
  }

  Future<List<TransactionItemRow>> getItemsForTransaction(
    String transactionId,
  ) =>
      (select(transactionItems)
            ..where((ti) => ti.transactionId.equals(transactionId)))
          .get();

  /// Writes a transaction and its items atomically.
  /// The outbox entry is written in the same outer db.transaction() call
  /// from the use-case layer (ADR-0004).
  Future<void> insertTransactionWithItems(
    TransactionsCompanion txCompanion,
    List<TransactionItemsCompanion> itemCompanions,
  ) async {
    await into(transactions).insert(txCompanion);
    await batch((b) => b.insertAll(transactionItems, itemCompanions));
  }

  /// ENH-008 — find the void row that references [originalId]. Append-only
  /// per ADR-0007: voiding inserts a NEW transaction (status=voided,
  /// voidedByTransactionId=originalId, mirrored-negative totals) rather than
  /// updating the original. UI uses this to mark originals as voided + to
  /// hide the "Batalkan" button after the fact.
  Future<TransactionRow?> getVoidForTransaction(String originalId) =>
      (select(transactions)
            ..where((t) =>
                t.voidedByTransactionId.equals(originalId) &
                t.status.equalsValue(TransactionStatus.voided)))
          .getSingleOrNull();

  Stream<TransactionRow?> watchVoidForTransaction(String originalId) =>
      (select(transactions)
            ..where((t) =>
                t.voidedByTransactionId.equals(originalId) &
                t.status.equalsValue(TransactionStatus.voided)))
          .watchSingleOrNull();
}
