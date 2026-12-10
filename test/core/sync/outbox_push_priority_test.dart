import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/domain/enums.dart';
import 'package:kopiyantea_pos/core/sync/sync_repository.dart';

void main() {
  group('outboxPushPriority', () {
    test('sorts parent catalog entities strictly before child/junction rows',
        () {
      expect(
        outboxPushPriority(OutboxEntityType.category),
        lessThan(outboxPushPriority(OutboxEntityType.product)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.product),
        lessThan(outboxPushPriority(OutboxEntityType.branchProduct)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.product),
        lessThan(outboxPushPriority(OutboxEntityType.productRecipe)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.product),
        lessThan(outboxPushPriority(OutboxEntityType.productOptionGroup)),
      );
    });

    test('sorts inventory and modifier parents strictly before dependents', () {
      expect(
        outboxPushPriority(OutboxEntityType.inventoryItem),
        lessThan(outboxPushPriority(OutboxEntityType.productRecipe)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.optionGroup),
        lessThan(outboxPushPriority(OutboxEntityType.optionItem)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.optionItem),
        lessThan(outboxPushPriority(OutboxEntityType.productOptionGroup)),
      );
    });

    test('sorts branch and master rows strictly before transactions', () {
      expect(
        outboxPushPriority(OutboxEntityType.branch),
        lessThan(outboxPushPriority(OutboxEntityType.transaction)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.branch),
        lessThan(outboxPushPriority(OutboxEntityType.branchProduct)),
      );
      expect(
        outboxPushPriority(OutboxEntityType.branchProduct),
        lessThan(outboxPushPriority(OutboxEntityType.transaction)),
      );
    });

    test('returns a positive priority for every OutboxEntityType', () {
      for (final type in OutboxEntityType.values) {
        expect(outboxPushPriority(type), greaterThan(0));
      }
    });
  });
}
