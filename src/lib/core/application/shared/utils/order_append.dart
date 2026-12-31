import 'package:acore/acore.dart' hide IRepository;
import 'package:whph/core/application/shared/services/abstraction/i_repository.dart';

const String _alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
const int _stepWidth = 6;
const int _rangeSize = 62 * 62 * 62 * 62 * 62 * 62;

/// Small against [_rangeSize], so that millions of items fit behind one another. Halving the space up to the
/// end, as [OrderRank.neighborRank] does, uses up a whole rank after about 190 items.
const int _step = 62 * 62;

/// The rank for a new item behind every item of [siblings].
///
/// A list with no rank left behind its last item is renumbered first; its visible order stays.
Future<String> appendOrderRank<T extends BaseEntity<String>>(
  IRepository<T, String> repository, {
  required CustomWhereFilter siblings,
  required String Function(T item) orderOf,
  required void Function(T item, String order) setOrder,
}) async {
  final last = await repository.getList(
    0,
    1,
    customWhereFilter: siblings,
    customOrder: [CustomOrder(field: 'order', direction: SortDirection.desc)],
  );
  final next = rankAfter(last.items.isEmpty ? null : orderOf(last.items.first));
  if (next != null) return next;

  final items = await repository.getAll(
    customWhereFilter: siblings,
    customOrder: [
      CustomOrder(field: 'order', direction: SortDirection.asc),
      CustomOrder(field: 'created_date', direction: SortDirection.asc),
      CustomOrder(field: 'id', direction: SortDirection.asc),
    ],
  );
  OrderRank.assignSequential<T>(items, setOrder: setOrder);
  await repository.updatePositions(items);
  return rankAfter(orderOf(items.last))!;
}

/// A rank behind [lastOrder], or `null` when none fits there.
String? rankAfter(String? lastOrder) {
  if (lastOrder == null) return OrderRank.initialRank;
  if (OrderRank.needsNormalization([lastOrder])) return null;
  final stepped = _leadingValue(lastOrder) + _step;
  if (stepped < _rangeSize) return _rankOf(stepped);
  if (OrderRank.cannotFit(beforeOrder: lastOrder)) return null;
  return OrderRank.neighborRank(beforeOrder: lastOrder);
}

/// The first [_stepWidth] digits of [rank] as a number.
int _leadingValue(String rank) => List.generate(_stepWidth, (i) => i < rank.length ? _alphabet.indexOf(rank[i]) : 0)
    .fold(0, (value, digit) => value * _alphabet.length + digit);

String _rankOf(int value) {
  final digits = List.filled(_stepWidth, '0');
  var rest = value;
  for (var i = _stepWidth - 1; i >= 0; i--) {
    digits[i] = _alphabet[rest % _alphabet.length];
    rest ~/= _alphabet.length;
  }
  return digits.join().replaceFirst(RegExp(r'0+$'), '');
}
