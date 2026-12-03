/// A set of sequence numbers kept as sorted, disjoint, inclusive ranges.
///
/// The relay stores which seqs of an origin are covered (held, delivered and
/// compacted, or declared absent by the author) and which were lost to
/// eviction. Ranges keep both sets small however long the history is.
final class SeqSet {
  SeqSet();

  /// Rebuilds a set from [toJson] output.
  factory SeqSet.fromJson(Object? json) {
    final set = SeqSet();
    if (json is! List) return set;
    for (final pair in json) {
      if (pair is List && pair.length == 2 && pair[0] is int && pair[1] is int) {
        set.addRange(pair[0] as int, pair[1] as int);
      }
    }
    return set;
  }

  // Flat list: [lo0, hi0, lo1, hi1, ...], ascending and non-adjacent.
  final List<int> _bounds = [];

  bool get isEmpty => _bounds.isEmpty;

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

  void addRange(int lo, int hi) {
    if (hi < lo) return;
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
    _bounds
      ..clear()
      ..addAll(kept);
  }

  void remove(int seq) => removeRange(seq, seq);

  void removeRange(int lo, int hi) {
    if (hi < lo) return;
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
    _bounds
      ..clear()
      ..addAll(kept);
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
