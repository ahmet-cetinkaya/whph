import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';

import 'relay_config.dart';

/// Per-group store-and-forward state (FR-104, FR-106, FR-107, FR-110).
///
/// One directory per token. Mailboxes hold opaque envelope frames the relay
/// cannot decrypt; member ids appear as directory names (part of the FR-120
/// metadata surface). Everything is rebuildable from member devices after a
/// wipe.
final class MailboxStore {
  MailboxStore(this.directory, this.config) {
    directory.createSync(recursive: true);
    _loadMeta();
  }

  /// The group's state directory (`<state-dir>/<token-prefix>`).
  final Directory directory;

  final RelayConfig config;

  static const _metaFileName = 'meta.json';
  static const _mailboxDirName = 'mailbox';

  Map<String, int> _evictedPerMember = {};
  DateTime? _lastCompletedSession;
  bool _dormantNoted = false;

  /// Envelopes dropped by oldest-first eviction since the last delivery
  /// (FR-107), per member.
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

  /// Creates the mailbox of [memberId] if the per-token cap allows it.
  ///
  /// Throws [MailboxCapExceeded] beyond [RelayConfig.mailboxCountLimit]
  /// (FR-107); the caller refuses the connection as auth-failure.
  Directory mailboxFor(String memberId) {
    final root = Directory('${directory.path}/$_mailboxDirName');
    final box = Directory('${root.path}/${_safe(memberId)}');
    if (!box.existsSync()) {
      int existing = 0;
      if (root.existsSync()) {
        existing = root.listSync().whereType<Directory>().length;
      }
      if (existing >= config.mailboxCountLimit) throw MailboxCapExceeded(existing);
      box.createSync(recursive: true);
    }
    return box;
  }

  /// Drops mailboxes that were created but never delivered to, and dormant
  /// groups entirely (FR-107/FR-110); called from the periodic sweep.
  void sweep() {
    final root = Directory('${directory.path}/$_mailboxDirName');
    if (!root.existsSync()) return;
    final cutoff = DateTime.now().subtract(config.idleMailboxReclaimAfter);
    for (final box in root.listSync().whereType<Directory>()) {
      final entries = box.listSync();
      if (entries.isEmpty && box.statSync().modified.isBefore(cutoff)) {
        box.deleteSync();
      }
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
  /// envelope covers (advisor finding 7: exact ranges, honest vectors).
  void store(String memberId, OriginId origin, int fromSeq, int toSeq, Uint8List envelopeFrame) {
    final box = mailboxFor(memberId);
    final name = '${_hex(origin.bytes)}-$fromSeq-${toSeq + 1}.env';
    final file = File('${box.path}/$name');
    file.writeAsBytesSync(envelopeFrame, flush: true);
    _evictOldestIfNeeded(box);
  }

  /// The stored envelopes of [memberId] ordered by origin then seq.
  List<StoredEnvelope> load(String memberId) {
    final box = mailboxFor(memberId);
    final stored = <StoredEnvelope>[];
    for (final entry in box.listSync()) {
      if (entry is! File || !entry.path.endsWith('.env')) continue;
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
  /// the receiving member acked the session that delivered it (FR-106).
  void delete(String memberId, OriginId origin, int fromSeq, int toSeq) {
    final box = mailboxFor(memberId);
    final file = File('${box.path}/${_hex(origin.bytes)}-$fromSeq-${toSeq + 1}.env');
    if (file.existsSync()) file.deleteSync();
  }

  /// Records a completed session (advances last-seen, FR-110) and persists
  /// the eviction counters snapshot.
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

  void _evictOldestIfNeeded(Directory box) {
    var total = 0;
    final files = <File>[];
    for (final entry in box.listSync()) {
      if (entry is! File || !entry.path.endsWith('.env')) continue;
      final length = entry.lengthSync();
      total += length;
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
      final member = _memberOf(box);
      _evictedPerMember[member] = (_evictedPerMember[member] ?? 0) + evicted;
    }
  }

  String _memberOf(Directory box) => box.uri.pathSegments.where((s) => s.isNotEmpty).last;

  void _loadMeta() {
    final file = File('${directory.path}/$_metaFileName');
    if (!file.existsSync()) return;
    try {
      final meta = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      final last = meta['last_completed_session'] as String?;
      if (last != null) _lastCompletedSession = DateTime.parse(last);
      _dormantNoted = (meta['dormant_noted'] as bool?) ?? false;
    } on FormatException {
      // Corrupt meta is equivalent to absent: last-seen restarts, which can
      // only delay reclaim, never trigger it early.
    }
  }

  void _writeMeta() {
    final file = File('${directory.path}/$_metaFileName');
    file.writeAsStringSync(
      jsonEncode({
        'last_completed_session': _lastCompletedSession?.toIso8601String(),
        'dormant_noted': _dormantNoted,
      }),
      flush: true,
    );
  }

  (OriginId, int, int)? _parseName(String name) {
    final stem = name.endsWith('.env') ? name.substring(0, name.length - 4) : name;
    final parts = stem.split('-');
    if (parts.length != 3) return null;
    final origin = _tryHex(parts[0]);
    final from = int.tryParse(parts[1]);
    final to = int.tryParse(parts[2]);
    if (origin == null || from == null || to == null) return null;
    return (OriginId(origin), from, to - 1);
  }

  static Uint8List? _tryHex(String hex) {
    if (hex.length != 32 || hex.length.isOdd) return null;
    final out = BytesBuilder();
    for (var i = 0; i < hex.length; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      out.addByte(byte);
    }
    return out.takeBytes();
  }

  static String _hex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Member ids become directory names; keep the filesystem happy without
  /// inventing a mapping table (the id is already non-secret metadata).
  static String _safe(String memberId) => memberId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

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

/// The per-token mailbox cap was exceeded (FR-107).
final class MailboxCapExceeded implements Exception {
  const MailboxCapExceeded(this.currentCount);

  final int currentCount;

  @override
  String toString() => 'MailboxCapExceeded($currentCount)';
}
