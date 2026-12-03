// ignore_for_file: implementation_imports
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/src/model/wire_bytes.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'owner_only.dart';
import 'relay_config.dart';

/// Per-group shared log and member state (FR-104, FR-106, FR-107, FR-110).
///
/// One directory per group holding an append-only envelope log per origin,
/// member static pins, cursors, and metadata. Envelopes are stored once per
/// group and served to all members above their cursor (except self-authored).
/// Files are written atomically (temp file + rename).
final class GroupLog {
  GroupLog(this.directory, this.config) {
    directory.createSync(recursive: true);
    restrictToOwner(directory);
    _loadMeta();
    _loadMembers();
    _scanLog();
  }

  /// The group's state directory.
  final Directory directory;

  final RelayConfig config;

  static const _metaFileName = 'meta.json';
  static const _membersFileName = 'members.json';
  static const _logDirName = 'log';
  static const _envelopeSuffix = '.env';
  static const _manifestSuffix = '.mf';
  static const _tempSuffix = '.tmp';

  /// Longest accepted member id (UTF-8 bytes).
  static const maxMemberIdBytes = 128;

  Map<String, int> _evictedPerMember = {};
  DateTime? _lastCompletedSession;
  bool _dormantNoted = false;

  // memberId -> { 'static': String, 'cursors': Map<String, int>, 'lastSession': String? }
  Map<String, Map<String, Object?>> _members = {};

  // origin -> sorted list of seqs
  final Map<OriginId, List<int>> _originSeqs = {};
  // origin -> seq -> file
  final Map<OriginId, Map<int, File>> _envelopeFiles = {};
  // origin -> seq -> manifest file
  final Map<OriginId, Map<int, File>> _manifestFiles = {};
  int _totalBytes = 0;
  int _acksSinceFlush = 0;

  /// Whether [memberId] may join: non-empty, bounded, no control characters.
  static bool isValidMemberId(String memberId) {
    if (memberId.isEmpty || utf8.encode(memberId).length > maxMemberIdBytes) return false;
    return !memberId.runes.any((r) => r < 0x20 || r == 0x7f);
  }

  /// Envelopes dropped by oldest-first eviction since the last call (FR-107),
  /// per member.
  Map<String, int> takeEvictionCounters() {
    final copy = Map.of(_evictedPerMember);
    _evictedPerMember = {};
    return copy;
  }

  DateTime? get lastCompletedSession => _lastCompletedSession;

  bool get isDormant {
    final last = _lastCompletedSession;
    if (last == null) return false;
    return DateTime.now().difference(last) > config.dormantAfter;
  }

  bool get isReclaimable {
    final last = _lastCompletedSession;
    if (last == null) return false;
    return DateTime.now().difference(last) > config.reclaimAfter;
  }

  bool get isDormantNoted => _dormantNoted;

  Directory get _logRoot => Directory('${directory.path}/$_logDirName');

  /// Binds [memberId] to [clientStaticHex] at first use and checks it on every
  /// later connection (drain defense). Throws [MailboxCapExceeded] beyond
  /// [RelayConfig.memberCountLimit].
  bool checkOrPin(String memberId, String clientStaticHex) {
    _gcPins();
    final member = _members[memberId];
    if (member != null) {
      return (member['static'] as String?) == clientStaticHex;
    }
    if (_members.length >= config.memberCountLimit) {
      throw MailboxCapExceeded(_members.length);
    }
    _members[memberId] = {
      'static': clientStaticHex,
      'cursors': <String, int>{},
      'lastSession': DateTime.now().toIso8601String(),
    };
    _writeMembers();
    return true;
  }

  /// Member ids known to the group (registered in `members.json`).
  List<String> memberIds() => _members.keys.toList();

  /// Highest contiguous acked seq for [memberId] on [origin].
  int getCursor(String memberId, OriginId origin) {
    final member = _members[memberId];
    if (member == null) return floorOf(origin);
    final cursors = member['cursors'] as Map<String, Object?>?;
    final seq = cursors?[_hex(origin.bytes)] as int?;
    if (seq != null) return seq;
    return floorOf(origin);
  }

  /// Updates [memberId]'s cursor for [origin] to [ackedSeq] (contiguous-only).
  void updateCursor(String memberId, OriginId origin, int ackedSeq) {
    final member = _members[memberId];
    if (member == null) return;
    final cursors = (member['cursors'] as Map<String, Object?>?) ?? {};
    final originKey = _hex(origin.bytes);
    final current = (cursors[originKey] as int?) ?? floorOf(origin);
    if (ackedSeq > current) {
      cursors[originKey] = ackedSeq;
      member['cursors'] = cursors;
      _acksSinceFlush++;
      if (_acksSinceFlush >= config.cursorFlushEvery) {
        flushCursors();
      }
    }
  }

  /// Sets cursor explicitly for testing below-floor lagging cursors.
  void setCursorForTest(String memberId, OriginId origin, int seq) {
    final member = _members[memberId];
    if (member == null) return;
    final cursors = (member['cursors'] as Map<String, Object?>?) ?? {};
    cursors[_hex(origin.bytes)] = seq;
    member['cursors'] = cursors;
    _writeMembers();
  }

  void flushCursors() {
    _acksSinceFlush = 0;
    _writeMembers();
  }

  /// Lowest sequence number present or deleted (log floor).
  int floorOf(OriginId origin) {
    final seqs = _originSeqs[origin];
    if (seqs == null || seqs.isEmpty) return 0;
    return seqs.first - 1;
  }

  /// Highest contiguous stored sequence number from floor.
  int topOf(OriginId origin) {
    final seqs = _originSeqs[origin];
    if (seqs == null || seqs.isEmpty) return 0;
    var expected = seqs.first;
    var highestContiguous = expected - 1;
    for (final s in seqs) {
      if (s == expected) {
        highestContiguous = s;
        expected++;
      } else if (s > expected) {
        break;
      }
    }
    return highestContiguous;
  }

  /// Relay vector for `VectorExchange`: top per origin, or min lagging cursor
  /// if any active pinned member's cursor is below floor.
  Map<OriginId, int> relayVector() {
    final vector = <OriginId, int>{};
    for (final origin in _originSeqs.keys) {
      final top = topOf(origin);
      final floor = floorOf(origin);
      int? minLagging;
      for (final memberEntry in _members.entries) {
        if (!_isActiveMember(memberEntry.key)) continue;
        final cursors = memberEntry.value['cursors'] as Map<String, Object?>?;
        final cursor = (cursors?[_hex(origin.bytes)] as int?) ?? floor;
        if (cursor < floor) {
          if (minLagging == null || cursor < minLagging) {
            minLagging = cursor;
          }
        }
      }
      vector[origin] = minLagging ?? top;
    }
    return vector;
  }

  bool _isActiveMember(String memberId) {
    final member = _members[memberId];
    if (member == null) return false;
    final lastStr = member['lastSession'] as String?;
    if (lastStr == null) return true;
    try {
      final last = DateTime.parse(lastStr);
      return DateTime.now().difference(last) <= config.dormantAfter;
    } on Object {
      return true;
    }
  }

  /// Appends one stored envelope for [origin] at [seq].
  void store(OriginId origin, int seq, Uint8List envelopeFrame) {
    if (seq < 0 || seq >= 9007199254740992) {
      throw ArgumentError.value(seq, 'seq', 'invalid sequence number (< 2^53)');
    }
    final originDir = Directory('${_logRoot.path}/${_hex(origin.bytes)}');
    originDir.createSync(recursive: true);
    final name = '${_seqName(seq)}$_envelopeSuffix';
    final file = File('${originDir.path}/$name');
    _writeAtomic(file, envelopeFrame);

    _originSeqs.putIfAbsent(origin, () => []).add(seq);
    _originSeqs[origin]!.sort();
    _envelopeFiles.putIfAbsent(origin, () => {})[seq] = file;
    _totalBytes += envelopeFrame.length;

    _evictOldestIfNeeded();
  }

  /// Stores an author-signed manifest covering a range.
  void storeManifest(OriginId origin, int fromSeq, int toSeq, Uint8List manifestBytes) {
    final originDir = Directory('${_logRoot.path}/${_hex(origin.bytes)}');
    originDir.createSync(recursive: true);
    final name = '${_seqName(fromSeq)}$_manifestSuffix';
    final file = File('${originDir.path}/$name');
    _writeAtomic(file, manifestBytes);
    _manifestFiles.putIfAbsent(origin, () => {})[fromSeq] = file;
    _totalBytes += manifestBytes.length;
    _evictOldestIfNeeded();
  }

  /// Loads all stored manifests; undecodable files are deleted.
  List<OriginManifest> loadManifests() {
    final manifests = <OriginManifest>[];
    for (final originEntry in _manifestFiles.entries) {
      for (final file in originEntry.value.values) {
        if (!file.existsSync()) continue;
        try {
          final reader = ByteReader(file.readAsBytesSync());
          final manifest = OriginManifest.readFrom(reader);
          reader.expectEnd('manifest');
          manifests.add(manifest);
        } on Object {
          file.deleteSync();
        }
      }
    }
    return manifests;
  }

  /// Deletes manifests that no longer cover any stored envelope.
  void pruneManifests() {
    for (final originEntry in _manifestFiles.entries) {
      final origin = originEntry.key;
      final seqs = _originSeqs[origin] ?? [];
      for (final entry in List.of(originEntry.value.entries)) {
        final fromSeq = entry.key;
        final file = entry.value;
        try {
          final reader = ByteReader(file.readAsBytesSync());
          final manifest = OriginManifest.readFrom(reader);
          final covers = seqs.any((s) => s > manifest.fromSeq && s <= manifest.toSeq);
          if (!covers) {
            _totalBytes -= file.lengthSync();
            file.deleteSync();
            originEntry.value.remove(fromSeq);
          }
        } on Object {
          file.deleteSync();
          originEntry.value.remove(fromSeq);
        }
      }
    }
  }

  /// Stored envelopes above [clientCursor] for [origin].
  List<StoredEnvelope> loadEnvelopesAbove(OriginId origin, int clientCursor) {
    final seqs = _originSeqs[origin] ?? [];
    final envMap = _envelopeFiles[origin] ?? {};
    final stored = <StoredEnvelope>[];
    for (final s in seqs) {
      if (s > clientCursor) {
        final file = envMap[s];
        if (file != null && file.existsSync()) {
          stored.add(StoredEnvelope(origin, s, s, file.readAsBytesSync()));
        }
      }
    }
    return stored;
  }

  /// Deletes a stored envelope file.
  void deleteEnvelope(OriginId origin, int seq) {
    final file = _envelopeFiles[origin]?.remove(seq);
    if (file != null && file.existsSync()) {
      _totalBytes -= file.lengthSync();
      file.deleteSync();
    }
    _originSeqs[origin]?.remove(seq);
  }

  /// Records a completed session, flushes cursors, and runs compaction.
  void recordCompletedSession() {
    _lastCompletedSession = DateTime.now();
    _dormantNoted = false;
    _writeMeta();
    flushCursors();
    compact();
  }

  void backdateLastSessionForTest(Duration age) {
    _lastCompletedSession = DateTime.now().subtract(age);
    _writeMeta();
  }

  /// Deletes envelopes passed by every active member's cursor.
  void compact() {
    _gcPins();
    pruneManifests();
    final activeMembers = _members.keys.where(_isActiveMember).toList();
    if (activeMembers.isEmpty) return;

    for (final origin in List.of(_originSeqs.keys)) {
      final seqs = _originSeqs[origin] ?? [];
      if (seqs.isEmpty) continue;
      var minCursor = activeMembers.map((m) => getCursor(m, origin)).reduce((a, b) => a < b ? a : b);
      final toDelete = seqs.where((s) => s <= minCursor).toList();
      for (final s in toDelete) {
        deleteEnvelope(origin, s);
      }
    }
  }

  /// Runs periodic sweep (dormancy, pin GC, reclaim, compaction).
  void sweep() {
    _markDormantIfDue();
    _gcPins();
    if (isReclaimable) {
      if (_logRoot.existsSync()) _logRoot.deleteSync(recursive: true);
      _logRoot.createSync(recursive: true);
      _originSeqs.clear();
      _envelopeFiles.clear();
      _manifestFiles.clear();
      _totalBytes = 0;
      _dormantNoted = true;
      _writeMeta();
    } else {
      compact();
    }
  }

  // --- internals -------------------------------------------------------------

  void _markDormantIfDue() {
    if (!isDormant || _dormantNoted) return;
    _dormantNoted = true;
    _writeMeta();
  }

  void _evictOldestIfNeeded() {
    if (_totalBytes <= config.logBytesLimit) return;
    final allFiles = <(File, bool, OriginId, int)>[];
    for (final entry in _envelopeFiles.entries) {
      final origin = entry.key;
      for (final seqEntry in entry.value.entries) {
        allFiles.add((seqEntry.value, false, origin, seqEntry.key));
      }
    }
    for (final entry in _manifestFiles.entries) {
      final origin = entry.key;
      for (final seqEntry in entry.value.entries) {
        allFiles.add((seqEntry.value, true, origin, seqEntry.key));
      }
    }
    allFiles.sort((a, b) => a.$1.statSync().modified.compareTo(b.$1.statSync().modified));

    var evictedCount = 0;
    for (final (file, isManifest, origin, seq) in allFiles) {
      if (_totalBytes <= config.logBytesLimit) break;
      if (!file.existsSync()) continue;
      final size = file.lengthSync();
      _totalBytes -= size;
      file.deleteSync();
      if (isManifest) {
        _manifestFiles[origin]?.remove(seq);
      } else {
        deleteEnvelope(origin, seq);
        evictedCount++;
      }
    }
    if (evictedCount > 0) {
      for (final memberId in _members.keys) {
        _evictedPerMember[memberId] = (_evictedPerMember[memberId] ?? 0) + evictedCount;
      }
    }
  }

  void _loadMeta() {
    final file = File('${directory.path}/$_metaFileName');
    if (!file.existsSync()) return;
    try {
      final meta = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      final last = meta['last_completed_session'] as String?;
      if (last != null) _lastCompletedSession = DateTime.parse(last);
      _dormantNoted = (meta['dormant_noted'] as bool?) ?? false;
    } on Object {
      // ignored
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
        for (final e in decoded.entries)
          e.key: e.value as Map<String, Object?>
      };
    } on Object {
      throw StateError('members.json in ${directory.path} is unreadable');
    }
  }

  void _writeMembers() {
    _writeAtomic(
      File('${directory.path}/$_membersFileName'),
      utf8.encode(jsonEncode(_members)),
    );
  }

  void _gcPins() {
    final cutoff = DateTime.now().subtract(config.reclaimAfter);
    final toRemove = <String>[];
    for (final entry in _members.entries) {
      final lastStr = entry.value['lastSession'] as String?;
      if (lastStr != null) {
        try {
          final last = DateTime.parse(lastStr);
          if (last.isBefore(cutoff)) {
            toRemove.add(entry.key);
          }
        } on Object {
          // ignored
        }
      }
    }
    if (toRemove.isNotEmpty) {
      for (final id in toRemove) {
        _members.remove(id);
      }
      _writeMembers();
    }
  }

  void _scanLog() {
    final root = _logRoot;
    if (!root.existsSync()) return;
    for (final originDir in root.listSync().whereType<Directory>()) {
      final originHex = originDir.uri.pathSegments.where((s) => s.isNotEmpty).last;
      final originBytes = _tryHex(originHex);
      if (originBytes == null) continue;
      final origin = OriginId(originBytes);

      for (final entry in originDir.listSync()) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (name.endsWith(_envelopeSuffix)) {
          final stem = name.substring(0, name.length - _envelopeSuffix.length);
          final seq = int.tryParse(stem);
          if (seq != null) {
            _originSeqs.putIfAbsent(origin, () => []).add(seq);
            _envelopeFiles.putIfAbsent(origin, () => {})[seq] = entry;
            _totalBytes += entry.lengthSync();
          }
        } else if (name.endsWith(_manifestSuffix)) {
          final stem = name.substring(0, name.length - _manifestSuffix.length);
          final seq = int.tryParse(stem);
          if (seq != null) {
            _manifestFiles.putIfAbsent(origin, () => {})[seq] = entry;
            _totalBytes += entry.lengthSync();
          }
        }
      }
    }
    for (final seqs in _originSeqs.values) {
      seqs.sort();
    }
  }

  static void _writeAtomic(File target, List<int> bytes) {
    final temp = File('${target.path}$_tempSuffix');
    temp.writeAsBytesSync(bytes, flush: true);
    temp.renameSync(target.path);
  }

  static String _seqName(int seq) => seq.toRadixString(10).padLeft(20, '0');

  static Uint8List? _tryHex(String hex) {
    if (hex.length != 32) return null;
    final out = BytesBuilder();
    for (var i = 0; i < hex.length; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      out.addByte(byte);
    }
    return out.takeBytes();
  }

  static String _hex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// One stored envelope with its exact declared range.
final class StoredEnvelope {
  const StoredEnvelope(this.origin, this.fromSeq, this.toSeq, this.frame);

  final OriginId origin;
  final int fromSeq;
  final int toSeq;
  final Uint8List frame;
}

/// The per-group cap was exceeded (FR-107).
final class MailboxCapExceeded implements Exception {
  const MailboxCapExceeded(this.currentCount);

  final int currentCount;

  @override
  String toString() => 'MailboxCapExceeded($currentCount)';
}
