import 'package:acore/acore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/shared/utils/order_append.dart';

void main() {
  void expectBehind(String? next, String last) {
    expect(next, isNotNull);
    expect(next!.compareTo(last), greaterThan(0));
    expect(OrderRank.needsNormalization([last, next]), isFalse);
  }

  test('the first item gets the initial rank', () {
    expect(rankAfter(null), OrderRank.initialRank);
  });

  test('a rank is found behind initial, legacy and short ranks without growing', () {
    for (final last in ['U', '1', 'kF3a9', OrderRank.fromLegacyDouble(64000)]) {
      final next = rankAfter(last);
      expectBehind(next, last);
      expect(next!.length, lessThanOrEqualTo(6));
    }
  });

  test('the ranks without room are the ones a text query for them selects', () {
    for (final last in ['U', 'zzzzyzzz', 'zzzzzyz', firstRankWithoutRoom, 'z' * 12]) {
      expect(rankAfter(last) == null, last.compareTo(firstRankWithoutRoom) >= 0, reason: last);
    }
  });

  test('no rank is left behind a full or an invalid rank', () {
    expect(rankAfter('z' * OrderRank.maxRankLength), isNull);
    expect(rankAfter('z' * (OrderRank.maxRankLength + 1)), isNull);
    expect(rankAfter('U0'), isNull);
  });
}
