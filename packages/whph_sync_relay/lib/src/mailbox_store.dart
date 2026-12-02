// ignore_for_file: implementation_imports
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/src/model/wire_bytes.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'owner_only.dart';
import 'relay_config.dart';

/// Per-group store-and-forward state (FR-104, FR-106, FR-107, FR-110).
///
/// One directory per group. Mailboxes hold opaque envelope frames the relay
/// cannot decrypt; member ids appear (hex-encoded) as directory names, part
/// of the FR-120 metadata surface. Everything is rebuildable from member
/// devices after a wipe. Files are written to a temporary name and renamed,
/// so a crash never leaves a truncated frame under a served name.
final class MailboxStore {
  MailboxStore(this.directory, this.config) {
    directory.createSync(recursive: true);
    restrictToOwner(directory);
    _loadMeta();
    _loadPins();
  }

  /// The group's state directory.
  final Directory directory;

  final RelayConfig config;

  static const _metaFileName = 'meta.json';
  static const _pinsFileName = 'pins.json';
  static const _mailboxDirName = 'mailbox';
  static const _envelopeSuffix = '.env';
  static const _manifestSuffix = '.mf';
  static const _tempSuffix = '.tmp';

  /// Longest accepted member id (UTF-8 bytes).
  static const maxMemberIdBytes = 128;

  Map<String, int> _evictedPerMember = {};
  Map<String, String> _pins = {};
  DateTime? _lastCompletedSession;
  bool _dormantNoted = false;

  /// Whether [memberId] may name a mailbox: non-empty, bounded, no control
  /// characters. Directory names are a hex encoding, so no other character
  /// can reach the filesystem.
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

  /// Whether the group's storage may be reclaimed (FR-110).
  bool get isReclaimable {
    final last = _lastCompletedSession;
    if (last == null) return false;
    return DateTime.now().difference(last) > config.reclaimAfter;
  }

  /// Whether the dormant flag was written to `meta.json` (FR-110).
  bool get isDormantNoted => _dormantNoted;

  Directory get _mailboxRoot => Directory('${directory.path}/$_mailboxDirName');

  /// Creates the mailbox of [memberId] if the per-group cap allows it.
  ///
  /// Throws [MailboxCapExceeded] beyond [RelayConfig.mailboxCountLimit]
  /// (FR-107); the caller refuses the connection as auth-failure.
  Directory mailboxFor(String memberId) {
    final box = Directory('${_mailboxRoot.path}/${_dirName(memberId)}');
    if (box.existsSync()) return box;
    final existing = _mailboxRoot.existsSync() ? _mailboxRoot.listSync().whereType<Directory>().length : 0;
    if (existing >= config.mailboxCountLimit) throw MailboxCapExceeded(existing);
    box.createSync(recursive: true);
    return box;
  }

  /// Member ids that have a mailbox: the group's known members.
  List<String> memberIds() {
    if (!_mailboxRoot.existsSync()) return const [];
    return [
      for (final dir in _mailboxRoot.listSync().whereType<Directory>())
        if (_memberOfDirName(dir.uri.pathSegments.where((s) => s.isNotEmpty).last) case final id?) id,
    ];
  }

  /// Binds [memberId] to [clientStaticHex] at first use and checks it on every
  /// later connection (drain defense). Pins are persisted and bounded by the
  /// mailbox cap. Returns false for a different static claiming a pinned id.
  bool checkOrPin(String memberId, String clientStaticHex) {
    final pinned = _pins[memberId];
    if (pinned != null) return pinned == clientStaticHex;
    if (_pins.length >= config.mailboxCountLimit) throw MailboxCapExceeded(_pins.length);
    _pins = {..._pins, memberId: clientStaticHex};
    _writeAtomic(File('${directory.path}/$_pinsFileName'), utf8.encode(jsonEncode(_pins)));
    return true;
  }

  /// Drops mailboxes that were created but never delivered to, marks the
  /// group dormant, and reclaims long-dormant groups (FR-107/FR-110); called
  /// from the periodic sweep.
  void sweep() {
    _markDormantIfDue();
    final root = _mailboxRoot;
    if (!root.existsSync()) return;
    final cutoff = DateTime.now().subtract(config.idleMailboxReclaimAfter);
    for (final box in root.listSync().whereType<Directory>()) {
      if (box.listSync().isEmpty && box.statSync().modified.isBefore(cutoff)) box.deleteSync();
    }
    if (isReclaimable) {
      // Whole-group reclaim: keep the directory, drop the mailboxes; the
      // members re-deliver from their own cursors on the next session.
      for (final box in root.listSync().whereType<Directory>()) {
        box.deleteSync(recursive: true);
      }
      _dormantNoted = true;
      _writeMeta();
    }
  }

  /// Appends one stored envelope for [memberId] under its declared seq
  /// range, evicting oldest files when the byte bound is exceeded.
  ///
  /// [origin] and [fromSeq]/[toSeq] name the exact single-seq range the
  /// envelope covers (exact ranges, honest vectors).
  void store(String memberId, OriginId origin, int fromSeq, int toSeq, Uint8List envelopeFrame) {
    final box = mailboxFor(memberId);
    final name = '${_hex(origin.bytes)}-$fromSeq-${toSeq + 1}$_envelopeSuffix';
    _writeAtomic(File('${box.path}/$name'), envelopeFrame);
    _evictOldestIfNeeded(box);
  }

  /// Keeps an author-signed manifest for [memberId] so it can be served beside
  /// the envelopes it covers (FR-105).
  void storeManifest(String memberId, OriginManifest manifest) {
    final box = mailboxFor(memberId);
    final w = ByteWriter();
    manifest.writeTo(w);
    final name = '${_hex(manifest.origin.bytes)}-${manifest.fromSeq}-${manifest.toSeq}$_manifestSuffix';
    _writeAtomic(File('${box.path}/$name'), w.take());
  }

  /// Manifests stored for [memberId]; undecodable files are deleted.
  List<OriginManifest> loadManifests(String memberId) {
    final box = mailboxFor(memberId);
    final manifests = <OriginManifest>[];
    for (final entry in box.listSync()) {
      if (entry is! File || !entry.path.endsWith(_manifestSuffix)) continue;
      try {
        final reader = ByteReader(entry.readAsBytesSync());
        final manifest = OriginManifest.readFrom(reader);
        reader.expectEnd('manifest');
        manifests.add(manifest);
      } on Object {
        entry.deleteSync();
      }
    }
    return manifests;
  }

  /// Deletes manifests of [memberId] that no longer cover any stored envelope.
  void pruneManifests(String memberId) {
    final box = mailboxFor(memberId);
    final seqsByOrigin = <String, List<int>>{};
    for (final e in load(memberId)) {
      seqsByOrigin.putIfAbsent(_hex(e.origin.bytes), () => []).add(e.fromSeq);
    }
    for (final entry in box.listSync()) {
      if (entry is! File || !entry.path.endsWith(_manifestSuffix)) continue;
      final parts = entry.uri.pathSegments.last.replaceAll(_manifestSuffix, '').split('-');
      final from = parts.length == 3 ? int.tryParse(parts[1]) : null;
      final to = parts.length == 3 ? int.tryParse(parts[2]) : null;
      final seqs = seqsByOrigin[parts.first];
      final covers = from != null && to != null && seqs != null && seqs.any((s) => s > from && s <= to);
      if (!covers) entry.deleteSync();
    }
  }

  /// The stored envelopes of [memberId] ordered by origin then seq.
  List<StoredEnvelope> load(String memberId) {
    final box = mailboxFor(memberId);
    final stored = <StoredEnvelope>[];
    for (final entry in box.listSync()) {
      if (entry is! File || !entry.path.endsWith(_envelopeSuffix)) continue;
      final parsed = _parseName(entry.uri.pathSegments.last);
      if (parsed == null) continue;
      stored.add(StoredEnvelope(parsed.$1, parsed.$2, parsed.$3, entry.readAsBytesSync()));
    }
    stored.sort((a, b) {
      final byOrigin = _compareBytes(a.origin.bytes, b.origin.bytes);
      if (byOrigin != 0) return byOrigin;
      return a.fromSeq.compareTo(b.fromSeq);
    });
    return stored;
  }

  /// Deletes the stored envelope identified by its exact range, called after
  /// the receiving member acked the session that delivered it (FR-106), or
  /// when its frame cannot be decoded.
  void delete(String memberId, OriginId origin, int fromSeq, int toSeq) {
    final box = mailboxFor(memberId);
    final file = File('${box.path}/${_hex(origin.bytes)}-$fromSeq-${toSeq + 1}$_envelopeSuffix');
    if (file.existsSync()) file.deleteSync();
  }

  /// Records a completed session (advances last-seen, FR-110).
  void recordCompletedSession() {
    _lastCompletedSession = DateTime.now();
    _dormantNoted = false;
    _writeMeta();
  }

  /// Test hook: moves last-seen back by [age] to exercise FR-110 windows.
  void backdateLastSessionForTest(Duration age) {
    _lastCompletedSession = DateTime.now().subtract(age);
    _writeMeta();
  }

  // --- internals -------------------------------------------------------------

  void _markDormantIfDue() {
    if (!isDormant || _dormantNoted) return;
    _dormantNoted = true;
    _writeMeta();
  }

  void _evictOldestIfNeeded(Directory box) {
    var total = 0;
    final files = <File>[];
    for (final entry in box.listSync()) {
      if (entry is! File || !entry.path.endsWith(_envelopeSuffix)) continue;
      total += entry.lengthSync();
      files.add(entry);
    }
    if (total <= config.mailboxBytesLimit) return;
    files.sort((a, b) => a.statSync().modified.compareTo(b.statSync().modified));
    var evicted = 0;
    for (final file in files) {
      if (total <= config.mailboxBytesLimit) break;
      total -= file.lengthSync();
      file.deleteSync();
      evicted++;
    }
    if (evicted > 0) {
      final member = _memberOfDirName(box.uri.pathSegments.where((s) => s.isNotEmpty).last) ?? 'unknown';
      _evictedPerMember[member] = (_evictedPerMember[member] ?? 0) + evicted;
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
      // Corrupt meta is equivalent to absent: last-seen restarts, which can
      // only delay reclaim, never trigger it early.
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

  void _loadPins() {
    final file = File('${directory.path}/$_pinsFileName');
    if (!file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      _pins = {for (final e in decoded.entries) e.key: e.value as String};
    } on Object {
      // A corrupt pin file must not silently unpin members: refuse to open
      // the group so the operator notices (the state dir can be wiped).
      throw StateError('pins.json in ${directory.path} is unreadable');
    }
  }

  /// Writes [bytes] to a temporary name, then renames it over [target].
  static void _writeAtomic(File target, List<int> bytes) {
    final temp = File('${target.path}$_tempSuffix');
    temp.writeAsBytesSync(bytes, flush: true);
    temp.renameSync(target.path);
  }

  (OriginId, int, int)? _parseName(String name) {
    final stem = name.endsWith(_envelopeSuffix) ? name.substring(0, name.length - _envelopeSuffix.length) : name;
    final parts = stem.split('-');
    if (parts.length != 3) return null;
    final origin = _tryHex(parts[0]);
    final from = int.tryParse(parts[1]);
    final to = int.tryParse(parts[2]);
    if (origin == null || from == null || to == null) return null;
    return (OriginId(origin), from, to - 1);
  }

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

  /// Injective, filesystem-safe directory name for a validated member id.
  static String _dirName(String memberId) {
    if (!isValidMemberId(memberId)) throw ArgumentError.value('<redacted>', 'memberId', 'invalid member id');
    return _hex(Uint8List.fromList(utf8.encode(memberId)));
  }

  static String? _memberOfDirName(String dirName) {
    try {
      final bytes = <int>[
        for (var i = 0; i + 1 < dirName.length; i += 2) int.parse(dirName.substring(i, i + 2), radix: 16),
      ];
      return utf8.decode(bytes);
    } on Object {
      return null;
    }
  }

  static int _compareBytes(Uint8List a, Uint8List b) {
    for (var i = 0; i < a.length && i < b.length; i++) {
      final d = a[i].compareTo(b[i]);
      if (d != 0) return d;
    }
    return a.length.compareTo(b.length);
  }
}

/// One stored envelope with its exact declared range.
final class StoredEnvelope {
  const StoredEnvelope(this.origin, this.fromSeq, this.toSeq, this.frame);

  final OriginId origin;
  final int fromSeq;
  final int toSeq;
  final Uint8List frame;
}

/// The per-group mailbox cap was exceeded (FR-107).
final class MailboxCapExceeded implements Exception {
  const MailboxCapExceeded(this.currentCount);

  final int currentCount;

  @override
  String toString() => 'MailboxCapExceeded($currentCount)';
}
