import 'dart:math';

import 'package:acore/acore.dart' hide IRepository;
import 'package:whph/core/application/shared/services/abstraction/i_repository.dart';

const String _alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
const int _stepWidth = 6;
const int _rangeSize = 62 * 62 * 62 * 62 * 62 * 62;

/// Small against [_rangeSize], so that millions of items fit behind one another. Halving the space up to the
/// end, as [OrderRank.neighborRank] does, uses up a whole rank after about 190 items.
const int _step = 62 * 62;

/// Where repaired ranks start: below the top of the range, with nearly half of it free behind them.
const String _repairedPrefix = 'V';

/// The lowest rank with no step left behind it. Ranks sort as text, so a query can select the lists that reach it.
final String firstRankWithoutRoom = _rankOf(_rangeSize - _step);

/// The rank for a new item behind every item of [siblings].
///
/// A list with no room behind its last item is renumbered first; its visible order stays.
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

  final items = await renumberList(repository, siblings: siblings, orderOf: orderOf, setOrder: setOrder);
  return rankAfter(orderOf(items.last))!;
}

/// Gives [siblings] ranks with room behind them, keeping their visible order, and returns them in it.
/// Modification dates stay as they are.
Future<List<T>> renumberList<T extends BaseEntity<String>>(
  IRepository<T, String> repository, {
  required CustomWhereFilter siblings,
  required String Function(T item) orderOf,
  required void Function(T item, String order) setOrder,
}) async {
  final items = await repository.getAll(
    customWhereFilter: siblings,
    customOrder: [
      CustomOrder(field: 'order', direction: SortDirection.asc),
      CustomOrder(field: 'created_date', direction: SortDirection.asc),
      CustomOrder(field: 'id', direction: SortDirection.asc),
    ],
  );
  final shortened = [for (final item in items) _shortened(orderOf(item))];
  if (shortened.every((rank) => rankAfter(rank) != null)) {
    for (final (index, item) in items.indexed) {
      setOrder(item, shortened[index]);
    }
  } else {
    OrderRank.assignSequential<T>(items, setOrder: setOrder);
  }
  await repository.updatePositions(items);
  return items;
}

/// A rank behind [lastOrder], or `null` when none fits there.
String? rankAfter(String? lastOrder) {
  if (lastOrder == null) return OrderRank.initialRank;
  if (OrderRank.needsNormalization([lastOrder])) return null;
  final stepped = _leadingValue(lastOrder) + _step;
  return stepped < _rangeSize ? _rankOf(stepped) : null;
}

/// [rank] with the run of top digits, which appending by halving grows, written as its length.
///
/// It depends on the rank alone and keeps the order of any two ranks, so devices that hold different items
/// still give every item they share the same rank.
String _shortened(String rank) {
  final rest = rank.replaceFirst(RegExp('^z+'), '');
  final topDigits = min(rank.length - rest.length, _alphabet.length - 1);
  return '$_repairedPrefix${_alphabet[topDigits]}$rest';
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
