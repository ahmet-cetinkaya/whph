import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';

import 'owner_only.dart';
import 'relay_config.dart';
import 'seq_set.dart';

/// Per-group shared log and member state (FR-104, FR-106, FR-107, FR-110).
///
/// One directory per group: an append-only envelope log per origin, one
/// manifest per declared range, `members.json` (pins, cursors, last seen),
/// `index.json` (per-origin coverage and lost ranges) and `meta.json`.
/// Envelopes are stored once per group and served to every member above its
/// cursor. Files are written atomically (temp file plus rename). After one
/// scan at startup nothing lists a directory on the request path.
///
/// Per origin the relay tracks two persisted range sets:
/// - covered: seqs it holds, delivered and compacted, or that the author
///   declared absent (superseded cells leave normal holes). The relay's
///   vector reports where coverage is contiguous from 1.
/// - lost: seqs it evicted or compacted away while a pinned member still
///   lacked them. A member whose cursor is below a lost seq is lagging; the
///   relay advertises that cursor so authors re-push (FR-106).
final class GroupLog {
  GroupLog(this.directory, this.config) {
    directory.createSync(recursive: true);
    restrictToOwner(directory);
    _loadMeta();
    _loadMembers();
    _loadIndex();
    _scanLog();
  }

  final Directory directory;
  final RelayConfig config;

  static const _metaFileName = 'meta.json';
  static const _membersFileName = 'members.json';
  static const _indexFileName = 'index.json';
  static const _logDirName = 'log';
  static const _envelopeSuffix = '.env';
  static const _manifestSuffix = '.mf';
  static const _tempSuffix = '.tmp';
  static const _seqNameWidth = 20;
  static const _originHexLength = 32;

  /// Longest accepted member id (UTF-8 bytes).
  static const maxMemberIdBytes = 128;

  /// Origins one group may hold; a token holder cannot create more.
  static const maxOrigins = 1024;

  /// Seqs stay below 2^53 so they survive a JSON round trip.
  static const maxSeq = 9007199254740991;

  Map<String, int> _evictedPerMember = {};
  DateTime? _lastCompletedSession;
  bool _dormantNoted = false;

  Map<String, _Member> _members = {};
  final Map<OriginId, _OriginState> _origins = {};
  int _totalBytes = 0;
  int _insertionCounter = 0;
  int _acksSinceFlush = 0;
  bool _indexDirty = false;

  /// Whether [memberId] may join: non-empty, bounded, no control characters.
  static bool isValidMemberId(String memberId) {
    if (memberId.isEmpty || utf8.encode(memberId).length > maxMemberIdBytes) return false;
    return !memberId.runes.any((r) => r < 0x20 || r == 0x7f);
  }

  Directory get _logRoot => Directory('${directory.path}/$_logDirName');

  DateTime? get lastCompletedSession => _lastCompletedSession;

  /// Newest sign of life: a completed session or a member connecting.
  DateTime? get _lastActivity {
    var newest = _lastCompletedSession;
    for (final member in _members.values) {
      if (newest == null || member.lastSeen.isAfter(newest)) newest = member.lastSeen;
    }
    return newest;
  }

  bool get isDormant {
    final last = _lastActivity;
    return last != null && DateTime.now().difference(last) > config.dormantAfter;
  }

  bool get isReclaimable {
    final last = _lastActivity;
    return last != null && DateTime.now().difference(last) > config.reclaimAfter;
  }

  bool get isDormantNoted => _dormantNoted;

  /// Envelopes dropped since the last call, per member whose cursor was below
  /// them (FR-107).
  Map<String, int> takeEvictionCounters() {
    final copy = Map.of(_evictedPerMember);
    _evictedPerMember = {};
    return copy;
  }

  // --- members and cursors -----------------------------------------------------

  /// Binds [memberId] to [clientStaticHex] at first use, checks it on every
  /// later connection (drain defense) and records that the member is here.
  /// Throws [MemberCapExceeded] beyond [RelayConfig.memberCountLimit].
  bool checkOrPin(String memberId, String clientStaticHex) {
    _gcPins();
    final member = _members[memberId];
    if (member != null) {
      if (member.staticHex != clientStaticHex) return false;
      member.lastSeen = DateTime.now();
      _writeMembers();
      return true;
    }
    if (_members.length >= config.memberCountLimit) throw MemberCapExceeded(_members.length);
    _members[memberId] = _Member(clientStaticHex, DateTime.now(), _startingCursors());
    _writeMembers();
    return true;
  }

  List<String> memberIds() => _members.keys.toList();

  /// Highest seq of [origin] the member holds contiguously; 0 when unknown.
  int cursorOf(String memberId, OriginId origin) => _members[memberId]?.cursors[_hex(origin)] ?? 0;

  /// Whether the relay lost any seq of [origin] inside `[from, to]`.
  bool hasLost(OriginId origin, int from, int to) => _origins[origin]?.lost.intersects(from, to) ?? false;

  /// Origins in which [memberId] lacks data the relay lost (relay-gap status
  /// until an author re-pushes it or the member syncs by LAN).
  List<OriginId> gapOrigins(String memberId) => [
        for (final entry in _origins.entries)
          if (_isLagging(entry.value, cursorOf(memberId, entry.key))) entry.key,
      ];

  /// Takes the member's own claim of what it holds (its vector entry): a
  /// device may have received the data by LAN, so this may move the cursor
  /// over lost seqs. Origins the log does not know are ignored.
  void observeClientVector(String memberId, OriginId origin, int heldThrough) {
    final member = _members[memberId];
    final state = _origins[origin];
    if (member == null || state == null) return;
    final claimed = heldThrough < topOf(origin) ? heldThrough : topOf(origin);
    if (claimed > (member.cursors[_hex(origin)] ?? 0)) {
      member.cursors[_hex(origin)] = claimed;
      _countAck();
    }
  }

  /// Acknowledges delivered [seqs] (ascending) of [origin] for [memberId]. The
  /// cursor moves only across seqs the member provably holds: it stops at a
  /// lost range, so data the relay no longer has is never skipped silently.
  void acknowledge(String memberId, OriginId origin, List<int> seqs) {
    final member = _members[memberId];
    final state = _origins[origin];
    if (member == null || state == null) return;
    var cursor = member.cursors[_hex(origin)] ?? 0;
    for (final seq in seqs) {
      if (seq <= cursor) continue;
      if (state.lost.intersects(cursor + 1, seq - 1)) break;
      cursor = seq;
    }
    if (cursor != (member.cursors[_hex(origin)] ?? 0)) {
      member.cursors[_hex(origin)] = cursor;
      _countAck();
    }
  }

  void flushCursors() {
    _acksSinceFlush = 0;
    _writeMembers();
  }

  // --- coverage and the relay vector ---------------------------------------------

  /// Highest seq up to which the relay's coverage of [origin] is contiguous.
  int topOf(OriginId origin) => _origins[origin]?.covered.contiguousFromOne ?? 0;

  /// Relay vector: coverage top per origin, lowered to the lowest cursor of an
  /// active lagging member so that authors re-push what was lost.
  Map<OriginId, int> relayVector() {
    final vector = <OriginId, int>{};
    for (final entry in _origins.entries) {
      var advertised = topOf(entry.key);
      for (final memberEntry in _members.entries) {
        if (!_isActive(memberEntry.value)) continue;
        final cursor = memberEntry.value.cursors[_hex(entry.key)] ?? 0;
        if (_isLagging(entry.value, cursor) && cursor < advertised) advertised = cursor;
      }
      vector[entry.key] = advertised;
    }
    return vector;
  }

  /// Seqs above [cursor] that the relay can serve now, ascending: stored and
  /// inside contiguous coverage. Lazy, so a large log is never listed at once.
  Iterable<(OriginId, int)> pendingFor(String memberId) sync* {
    for (final origin in _origins.keys.toList()) {
      final top = topOf(origin);
      final cursor = cursorOf(memberId, origin);
      final seqs = _origins[origin]?.seqs.where((s) => s > cursor && s <= top).toList() ?? const <int>[];
      for (final seq in seqs) {
        yield (origin, seq);
      }
    }
  }

  // --- storing -------------------------------------------------------------------

  /// Stores one envelope. First write wins: a seq already held, or one the
  /// relay already delivered and compacted, is ignored. Returns whether the
  /// frame was stored.
  bool store(OriginId origin, int seq, Uint8List frame) {
    if (seq < 1 || seq > maxSeq) throw ArgumentError.value(seq, 'seq', 'outside 1..2^53-1');
    final state = _stateFor(origin);
    if (state.entries.containsKey(seq)) return false;
    if (state.covered.contains(seq) && !state.lost.contains(seq)) return false;
    // A re-push of lost data is stored only while the cap has room; if it
    // evicted the oldest data again the two would trade places forever and the
    // lagging member would never settle. Otherwise the member keeps its gap
    // status until it syncs by LAN.
    if (state.lost.contains(seq) && _totalBytes + frame.length > config.logBytesLimit) return false;

    final file = _envelopeFile(origin, seq);
    _writeAtomic(file, frame);
    state.entries[seq] = _Entry(file, frame.length, ++_insertionCounter);
    _insertSorted(state.seqs, seq);
    state.covered.add(seq);
    state.lost.remove(seq);
    _totalBytes += frame.length;
    _indexDirty = true;
    _evictOldestIfNeeded();
    return true;
  }

  /// Records that the author declared `(from, to]` of [origin] in a batch that
  /// carried envelopes for [present]. The other seqs in the range are
  /// superseded cells, not missing data, so they stop counting as lost; seqs
  /// in [present] that the cap evicted again keep counting as lost.
  void declareCoverage(OriginId origin, int from, int to, {Iterable<int> present = const []}) {
    if (from < 0 || to <= from || to > maxSeq) throw ArgumentError('invalid range ($from, $to]');
    final state = _stateFor(origin);
    state.covered.addRange(from + 1, to);
    var holeStart = from + 1;
    for (final seq in (present.where((s) => s > from && s <= to).toList()..sort())) {
      state.lost.removeRange(holeStart, seq - 1);
      holeStart = seq + 1;
    }
    state.lost.removeRange(holeStart, to);
    _indexDirty = true;
  }

  /// Stores one author-signed manifest, keyed by its declared range. Returns
  /// false when that range is already stored.
  bool storeManifest(OriginId origin, int from, int to, Uint8List bytes) {
    final state = _stateFor(origin);
    if (state.manifests.any((m) => m.from == from && m.to == to)) return false;
    final file = File('${_originDir(origin).path}/${_seqName(from)}-${_seqName(to)}$_manifestSuffix');
    _writeAtomic(file, bytes);
    state.manifests.add(_ManifestRef(from, to, file, bytes.length));
    _totalBytes += bytes.length;
    _evictOldestIfNeeded();
    return true;
  }

  /// Stored manifests of [origin] whose range contains [seq].
  List<ManifestRef> manifestsCovering(OriginId origin, int seq) => [
        for (final m in _origins[origin]?.manifests ?? const <_ManifestRef>[])
          if (seq > m.from && seq <= m.to) ManifestRef(origin, m.from, m.to, m.size),
      ];

  Uint8List? readManifest(ManifestRef ref) {
    final stored = _origins[ref.origin]?.manifests.where((m) => m.from == ref.from && m.to == ref.to);
    if (stored == null || stored.isEmpty) return null;
    return _readOrNull(stored.first.file);
  }

  /// Seqs of [origin] whose envelope the log holds, ascending.
  List<int> heldSeqs(OriginId origin) => List.unmodifiable(_origins[origin]?.seqs ?? const <int>[]);

  /// The stored frame for [seq], or null if it is gone.
  Uint8List? readEnvelope(OriginId origin, int seq) {
    final entry = _origins[origin]?.entries[seq];
    return entry == null ? null : _readOrNull(entry.file);
  }

  /// Deletes an envelope that cannot be served and marks it lost, so authors
  /// re-push it.
  void discardUnreadable(OriginId origin, int seq) {
    _removeEnvelope(origin, seq);
    _origins[origin]?.lost.add(seq);
    _indexDirty = true;
  }

  // --- sessions, compaction, sweep ---------------------------------------------

  /// Persists coverage and lost ranges; called once per accepted batch so a
  /// crash cannot make the relay forget what it advertised.
  void persistIndex() => _writeIndexIfDirty();

  /// Records a completed session for [memberId]: refreshes the member's
  /// last-seen (FR-110, keeps its pin alive), persists cursors and compacts.
  void recordCompletedSession(String memberId) {
    final now = DateTime.now();
    _lastCompletedSession = now;
    _dormantNoted = false;
    _members[memberId]?.lastSeen = now;
    _writeMeta();
    compact();
  }

  /// Deletes envelopes that every active member has passed. Cursors are
  /// persisted first, so a crash never leaves deleted data behind a cursor
  /// that was only in memory.
  void compact() {
    _gcPins();
    flushCursors();
    final active = _members.values.where(_isActive).toList();
    if (active.isNotEmpty) {
      for (final origin in _origins.keys.toList()) {
        _compactOrigin(origin, active);
      }
    }
    _pruneManifests();
    _writeIndexIfDirty();
  }

  /// Periodic sweep: dormancy (FR-110), pin GC, reclaim, compaction.
  void sweep() {
    _markDormantIfDue();
    _gcPins();
    if (isReclaimable) {
      _reclaim();
    } else {
      compact();
    }
  }

  void backdateLastSessionForTest(Duration age) {
    final stamp = DateTime.now().subtract(age);
    _lastCompletedSession = stamp;
    for (final member in _members.values) {
      member.lastSeen = stamp;
    }
    _writeMeta();
  }

  // --- internals -----------------------------------------------------------------

  void _compactOrigin(OriginId origin, List<_Member> active) {
    final state = _origins[origin]!;
    final key = _hex(origin);
    final passedByActive = active.map((m) => m.cursors[key] ?? 0).reduce((a, b) => a < b ? a : b);
    final sleepers = _members.values.where((m) => !_isActive(m)).map((m) => m.cursors[key] ?? 0);
    final lowestSleeper = sleepers.isEmpty ? null : sleepers.reduce((a, b) => a < b ? a : b);

    var deletedThrough = 0;
    for (final seq in state.seqs.where((s) => s <= passedByActive).toList()) {
      _removeEnvelope(origin, seq);
      deletedThrough = seq;
    }
    // A dormant member that lacks what was just compacted is behind a lost
    // range: it must not skip it silently when it returns (FR-106).
    if (lowestSleeper != null && lowestSleeper < deletedThrough) {
      state.lost.addRange(lowestSleeper + 1, deletedThrough);
    }
    if (deletedThrough > 0) _indexDirty = true;
  }

  bool _isLagging(_OriginState state, int cursor) => state.lost.intersects(cursor + 1, maxSeq);

  bool _isActive(_Member member) => DateTime.now().difference(member.lastSeen) <= config.dormantAfter;

  /// A joining member starts where the retained history starts, so it
  /// receives what the relay still holds and is not counted as lagging.
  Map<String, int> _startingCursors() => {
        for (final entry in _origins.entries)
          _hex(entry.key): entry.value.seqs.isEmpty ? topOf(entry.key) : entry.value.seqs.first - 1,
      };

  void _countAck() {
    _acksSinceFlush++;
    if (_acksSinceFlush >= config.cursorFlushEvery) flushCursors();
  }

  _OriginState _stateFor(OriginId origin) {
    final existing = _origins[origin];
    if (existing != null) return existing;
    if (_origins.length >= maxOrigins) throw OriginCapExceeded(_origins.length);
    return _origins[origin] = _OriginState();
  }

  void _removeEnvelope(OriginId origin, int seq) {
    final state = _origins[origin];
    final entry = state?.entries.remove(seq);
    if (state == null || entry == null) return;
    state.seqs.remove(seq);
    _totalBytes -= entry.size;
    try {
      entry.file.deleteSync();
    } on FileSystemException {
      // Already gone; the in-memory index is what serves requests.
    }
  }

  void _pruneManifests() {
    for (final state in _origins.values) {
      state.manifests.removeWhere((m) {
        if (_hasSeqIn(state.seqs, m.from, m.to)) return false;
        _totalBytes -= m.size;
        try {
          m.file.deleteSync();
        } on FileSystemException {
          // Already gone.
        }
        return true;
      });
    }
  }

  static bool _hasSeqIn(List<int> sorted, int from, int to) {
    var lo = 0;
    var hi = sorted.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sorted[mid] <= from) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo < sorted.length && sorted[lo] <= to;
  }

  static void _insertSorted(List<int> sorted, int value) {
    var lo = 0;
    var hi = sorted.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sorted[mid] < value) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    sorted.insert(lo, value);
  }

  /// Evicts the oldest-inserted envelope of an origin's lowest seqs until the
  /// log fits. Per origin the evicted seqs are always the lowest, so what is
  /// lost stays a clean prefix that the lost set records.
  void _evictOldestIfNeeded() {
    if (_totalBytes <= config.logBytesLimit) return;
    _pruneManifests();
    var evicted = 0;
    while (_totalBytes > config.logBytesLimit) {
      final victim = _oldestOrigin();
      if (victim == null) break;
      final seq = _origins[victim]!.seqs.first;
      for (final entry in _members.entries) {
        if ((entry.value.cursors[_hex(victim)] ?? 0) < seq) {
          _evictedPerMember[entry.key] = (_evictedPerMember[entry.key] ?? 0) + 1;
        }
      }
      _removeEnvelope(victim, seq);
      _origins[victim]!.lost.add(seq);
      evicted++;
    }
    if (evicted > 0) _indexDirty = true;
  }

  OriginId? _oldestOrigin() {
    OriginId? oldest;
    var oldestOrder = 0;
    for (final entry in _origins.entries) {
      if (entry.value.seqs.isEmpty) continue;
      final order = entry.value.entries[entry.value.seqs.first]!.order;
      if (oldest == null || order < oldestOrder) {
        oldest = entry.key;
        oldestOrder = order;
      }
    }
    return oldest;
  }

  void _reclaim() {
    if (_logRoot.existsSync()) _logRoot.deleteSync(recursive: true);
    _logRoot.createSync(recursive: true);
    _origins.clear();
    _totalBytes = 0;
    for (final member in _members.values) {
      member.cursors.clear();
    }
    _dormantNoted = true;
    _writeMeta();
    _writeMembers();
    _indexDirty = true;
    _writeIndexIfDirty();
  }

  void _markDormantIfDue() {
    if (!isDormant || _dormantNoted) return;
    _dormantNoted = true;
    _writeMeta();
  }

  void _gcPins() {
    final cutoff = DateTime.now().subtract(config.reclaimAfter);
    final before = _members.length;
    _members.removeWhere((_, member) => member.lastSeen.isBefore(cutoff));
    if (_members.length != before) _writeMembers();
  }

  // --- persistence ---------------------------------------------------------------

  void _loadMeta() {
    final file = File('${directory.path}/$_metaFileName');
    if (!file.existsSync()) return;
    try {
      final meta = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      final last = meta['last_completed_session'] as String?;
      if (last != null) _lastCompletedSession = DateTime.parse(last);
      _dormantNoted = (meta['dormant_noted'] as bool?) ?? false;
    } on Object {
      throw StateError('meta.json in ${directory.path} is unreadable');
    }
  }

  void _writeMeta() {
    _writeAtomic(
      File('${directory.path}/$_metaFileName'),
      utf8.encode(jsonEncode({
        'last_completed_session': _lastCompletedSession?.toIso8601String(),
        'dormant_noted': _dormantNoted,
      })),
    );
  }

  void _loadMembers() {
    final file = File('${directory.path}/$_membersFileName');
    if (!file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      _members = {
        for (final e in decoded.entries) e.key: _Member.fromJson(e.value as Map<String, Object?>),
      };
    } on Object {
      throw StateError('members.json in ${directory.path} is unreadable');
    }
  }

  void _writeMembers() {
    _writeAtomic(
      File('${directory.path}/$_membersFileName'),
      utf8.encode(jsonEncode({for (final e in _members.entries) e.key: e.value.toJson()})),
    );
  }

  void _loadIndex() {
    final file = File('${directory.path}/$_indexFileName');
    if (!file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      for (final entry in decoded.entries) {
        final bytes = _tryHex(entry.key);
        if (bytes == null) continue;
        final value = entry.value as Map<String, Object?>;
        _origins[OriginId(bytes)] = _OriginState()
          ..covered.addAll(SeqSet.fromJson(value['covered']))
          ..lost.addAll(SeqSet.fromJson(value['lost']));
      }
    } on Object {
      throw StateError('index.json in ${directory.path} is unreadable');
    }
  }

  void _writeIndexIfDirty() {
    if (!_indexDirty) return;
    _indexDirty = false;
    _writeAtomic(
      File('${directory.path}/$_indexFileName'),
      utf8.encode(jsonEncode({
        for (final entry in _origins.entries)
          _hex(entry.key): {'covered': entry.value.covered.toJson(), 'lost': entry.value.lost.toJson()},
      })),
    );
  }

  /// Builds the in-memory index from the files, once at startup, and drops
  /// temporary files a crash left behind.
  void _scanLog() {
    final root = _logRoot;
    if (!root.existsSync()) return;
    for (final originDir in root.listSync().whereType<Directory>()) {
      final bytes = _tryHex(originDir.uri.pathSegments.where((s) => s.isNotEmpty).last);
      if (bytes == null) continue;
      final origin = OriginId(bytes);
      final state = _stateFor(origin);
      for (final file in originDir.listSync().whereType<File>()) {
        _indexFile(state, file);
      }
      state.seqs.sort();
      for (final seq in state.seqs) {
        state.covered.add(seq);
      }
    }
    _writeIndexIfDirty();
  }

  void _indexFile(_OriginState state, File file) {
    final name = file.uri.pathSegments.last;
    if (name.endsWith(_tempSuffix)) {
      file.deleteSync();
    } else if (name.endsWith(_envelopeSuffix)) {
      final seq = int.tryParse(name.substring(0, name.length - _envelopeSuffix.length));
      if (seq == null) return;
      final size = file.lengthSync();
      state.entries[seq] = _Entry(file, size, ++_insertionCounter);
      state.seqs.add(seq);
      _totalBytes += size;
    } else if (name.endsWith(_manifestSuffix)) {
      final parts = name.substring(0, name.length - _manifestSuffix.length).split('-');
      final from = parts.length == 2 ? int.tryParse(parts[0]) : null;
      final to = parts.length == 2 ? int.tryParse(parts[1]) : null;
      if (from == null || to == null) return;
      final size = file.lengthSync();
      state.manifests.add(_ManifestRef(from, to, file, size));
      _totalBytes += size;
    }
  }

  Directory _originDir(OriginId origin) {
    final dir = Directory('${_logRoot.path}/${_hex(origin)}');
    dir.createSync(recursive: true);
    return dir;
  }

  File _envelopeFile(OriginId origin, int seq) => File('${_originDir(origin).path}/${_seqName(seq)}$_envelopeSuffix');

  static Uint8List? _readOrNull(File file) {
    try {
      return file.readAsBytesSync();
    } on FileSystemException {
      return null;
    }
  }

  static void _writeAtomic(File target, List<int> bytes) {
    final temp = File('${target.path}$_tempSuffix');
    temp.writeAsBytesSync(bytes, flush: true);
    temp.renameSync(target.path);
  }

  static String _seqName(int seq) => seq.toRadixString(10).padLeft(_seqNameWidth, '0');

  static Uint8List? _tryHex(String hex) {
    if (hex.length != _originHexLength) return null;
    final out = BytesBuilder();
    for (var i = 0; i < hex.length; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      out.addByte(byte);
    }
    return out.takeBytes();
  }

  static String _hex(OriginId origin) => origin.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// A manifest the log holds, named by its declared range.
final class ManifestRef {
  const ManifestRef(this.origin, this.from, this.to, this.size);

  final OriginId origin;
  final int from;
  final int to;
  final int size;
}

final class _Member {
  _Member(this.staticHex, this.lastSeen, this.cursors);

  factory _Member.fromJson(Map<String, Object?> json) => _Member(
        json['static'] as String,
        DateTime.parse(json['last_seen'] as String),
        {for (final e in (json['cursors'] as Map<String, Object?>).entries) e.key: e.value as int},
      );

  final String staticHex;
  DateTime lastSeen;
  final Map<String, int> cursors;

  Map<String, Object?> toJson() => {
        'static': staticHex,
        'last_seen': lastSeen.toIso8601String(),
        'cursors': cursors,
      };
}

final class _OriginState {
  final List<int> seqs = [];
  final Map<int, _Entry> entries = {};
  final List<_ManifestRef> manifests = [];
  final SeqSet covered = SeqSet();
  final SeqSet lost = SeqSet();
}

final class _Entry {
  const _Entry(this.file, this.size, this.order);

  final File file;
  final int size;
  final int order;
}

final class _ManifestRef {
  const _ManifestRef(this.from, this.to, this.file, this.size);

  final int from;
  final int to;
  final File file;
  final int size;
}

/// The per-group member cap was exceeded (FR-107).
final class MemberCapExceeded implements Exception {
  const MemberCapExceeded(this.currentCount);

  final int currentCount;

  @override
  String toString() => 'MemberCapExceeded($currentCount)';
}

/// The per-group origin cap was exceeded.
final class OriginCapExceeded implements Exception {
  const OriginCapExceeded(this.currentCount);

  final int currentCount;

  @override
  String toString() => 'OriginCapExceeded($currentCount)';
}
