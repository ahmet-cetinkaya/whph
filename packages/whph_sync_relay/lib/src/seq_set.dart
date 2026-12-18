import 'dart:math' as math;

/// A set of sequence numbers kept as sorted, disjoint, inclusive ranges.
///
/// The relay stores which seqs of an origin are covered (held, delivered and
/// compacted, or declared absent by the author) and which were lost to
/// eviction. Ranges keep both sets small however long the history is.
final class SeqSet {
  SeqSet();

  /// Rebuilds a set from [toJson] output in one pass. Throws a
  /// [FormatException] unless the ranges hold seqs of 1 or more and are
  /// sorted, disjoint and non-adjacent, as [toJson] writes them; null gives an
  /// empty set.
  factory SeqSet.fromJson(Object? json) {
    final set = SeqSet();
    if (json == null) return set;
    if (json is! List) throw const FormatException('a seq set is a list of ranges');
    for (final pair in json) {
      if (pair is! List || pair.length != 2 || pair[0] is! int || pair[1] is! int) {
        throw const FormatException('a range is a pair of ints');
      }
      final lo = pair[0] as int;
      final hi = pair[1] as int;
      // Both bounds are 1 or more, so the difference cannot overflow.
      final followsPrevious = set._bounds.isEmpty || lo - set._bounds.last > 1;
      if (lo < 1 || hi < lo || !followsPrevious) {
        throw const FormatException('ranges must hold seqs of 1 or more, sorted, disjoint and non-adjacent');
      }
      set._bounds.addAll([lo, hi]);
    }
    return set;
  }

  // Flat list: [lo0, hi0, lo1, hi1, ...], ascending and non-adjacent.
  final List<int> _bounds = [];

  bool get isEmpty => _bounds.isEmpty;

  /// Number of disjoint ranges, the unit the relay's range caps count.
  int get rangeCount => _bounds.length ~/ 2;

  SeqSet copy() => SeqSet().._bounds.addAll(_bounds);

  /// Highest seq in the set below [seq], or 0.
  int highestBelow(int seq) {
    for (var i = _bounds.length - 2; i >= 0; i -= 2) {
      if (_bounds[i] < seq) return _bounds[i + 1] < seq ? _bounds[i + 1] : seq - 1;
    }
    return 0;
  }

  /// Adds the seqs of [other] that lie in `[lo, hi]`.
  void addOverlap(SeqSet other, int lo, int hi) {
    for (var i = 0; i < other._bounds.length; i += 2) {
      if (other._bounds[i] > hi) return;
      addRange(math.max(other._bounds[i], lo), math.min(other._bounds[i + 1], hi));
    }
  }

  void clear() => _bounds.clear();

  bool contains(int seq) => _rangeIndexContaining(seq) != null;

  /// Whether any seq in `[lo, hi]` is in the set.
  bool intersects(int lo, int hi) {
    if (hi < lo) return false;
    for (var i = 0; i < _bounds.length; i += 2) {
      if (_bounds[i] > hi) return false;
      if (_bounds[i + 1] >= lo) return true;
    }
    return false;
  }

  /// Highest seq `h` such that every seq in `[1, h]` is in the set, or 0.
  int get contiguousFromOne {
    if (_bounds.isEmpty || _bounds[0] > 1) return 0;
    return _bounds[1];
  }

  /// First seq in the set that is greater than [after], or null.
  int? firstAbove(int after) {
    for (var i = 0; i < _bounds.length; i += 2) {
      if (_bounds[i + 1] > after) return _bounds[i] > after ? _bounds[i] : after + 1;
    }
    return null;
  }

  /// The ranges of the set above [after], as inclusive `[lo, hi]` pairs.
  List<(int, int)> rangesAbove(int after) => [
        for (var i = 0; i < _bounds.length; i += 2)
          if (_bounds[i + 1] > after) (_bounds[i] > after ? _bounds[i] : after + 1, _bounds[i + 1]),
      ];

  /// Highest seq in the set, or 0.
  int get highest => _bounds.isEmpty ? 0 : _bounds.last;

  void add(int seq) => addRange(seq, seq);

  void addAll(SeqSet other) {
    for (var i = 0; i < other._bounds.length; i += 2) {
      addRange(other._bounds[i], other._bounds[i + 1]);
    }
  }

  /// Adds `[lo, hi]` and returns whether the set changed.
  bool addRange(int lo, int hi) {
    if (hi < lo) return false;
    final kept = <int>[];
    var newLo = lo;
    var newHi = hi;
    var inserted = false;
    for (var i = 0; i < _bounds.length; i += 2) {
      final a = _bounds[i];
      final b = _bounds[i + 1];
      if (b < newLo - 1) {
        kept
          ..add(a)
          ..add(b);
      } else if (a > newHi + 1) {
        if (!inserted) {
          kept
            ..add(newLo)
            ..add(newHi);
          inserted = true;
        }
        kept
          ..add(a)
          ..add(b);
      } else {
        if (a < newLo) {
          newLo = a;
        }
        if (b > newHi) {
          newHi = b;
        }
      }
    }
    if (!inserted) {
      kept
        ..add(newLo)
        ..add(newHi);
    }
    return _replaceBounds(kept);
  }

  void remove(int seq) => removeRange(seq, seq);

  /// Removes `[lo, hi]` and returns whether the set changed.
  bool removeRange(int lo, int hi) {
    if (hi < lo) return false;
    final kept = <int>[];
    for (var i = 0; i < _bounds.length; i += 2) {
      final a = _bounds[i];
      final b = _bounds[i + 1];
      if (b < lo || a > hi) {
        kept
          ..add(a)
          ..add(b);
        continue;
      }
      if (a < lo) {
        kept.addAll([a, lo - 1]);
      }
      if (b > hi) {
        kept.addAll([hi + 1, b]);
      }
    }
    return _replaceBounds(kept);
  }

  bool _replaceBounds(List<int> bounds) {
    var same = bounds.length == _bounds.length;
    for (var i = 0; same && i < bounds.length; i++) {
      same = bounds[i] == _bounds[i];
    }
    if (same) return false;
    _bounds
      ..clear()
      ..addAll(bounds);
    return true;
  }

  List<List<int>> toJson() => [
        for (var i = 0; i < _bounds.length; i += 2) [_bounds[i], _bounds[i + 1]],
      ];

  int? _rangeIndexContaining(int seq) {
    for (var i = 0; i < _bounds.length; i += 2) {
      if (_bounds[i] > seq) return null;
      if (_bounds[i + 1] >= seq) return i;
    }
    return null;
  }
}
