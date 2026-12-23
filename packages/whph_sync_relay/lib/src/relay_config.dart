import 'dart:typed_data';

import 'trusted_proxy.dart';

/// Tuning knobs and defaults of the relay (FR-107, FR-110, FR-103).
///
/// Thresholds are the relay's own, not the LAN pairing limiter's: several
/// group members may legitimately sit behind one NAT address and reconnect
/// on the scheduler cadence, so the pairing-tuned 1/second would lock them
/// out.
final class RelayConfig {
  const RelayConfig({
    this.maxConcurrentConnections = 16,
    this.maxConnectionsPerSource = 4,
    this.maxConnectionsPerGroup = 4,
    this.maxPendingConnections = 64,
    this.maxPendingPerSource = 2,
    this.maxAcceptsPerSourcePer10s = 8,
    this.minSecondsBetweenHandshakesPerSource = 10,
    this.handshakesPerSecond = 20,
    this.handshakeBurst = 40,
    this.handshakeDeadline = const Duration(seconds: 10),
    this.idleFrameTimeout = const Duration(seconds: 90),
    this.logBytesLimit = 1024 * 1024 * 1024,
    this.memberCountLimit = 32,
    this.cursorFlushEvery = 50,
    this.dormantAfter = const Duration(days: 30),
    this.reclaimAfter = const Duration(days: 90),
    this.sessionDeadline = const Duration(minutes: 15),
    this.maxIngestEnvelopesPerSession = 20000,
    this.maxIngestBytesPerSession = 128 * 1024 * 1024,
    this.maxIngestManifestsPerSession = 4096,
    this.maxManifestsPerOrigin = 4096,
    this.maxManifestsCoveringSeq = 4,
    this.maxRangesPerSeqSet = 1024,
    this.maxRangesPerGroup = 16384,
    this.maxTrackedSources = 4096,
    this.trustedProxies = const [],
  });

  /// Most simultaneous member sessions, counted once the group token check
  /// passed (FR-103 hardening).
  final int maxConcurrentConnections;

  /// Most simultaneous member sessions from one source (an IPv6 /56).
  final int maxConnectionsPerSource;

  /// Most simultaneous member sessions of one group, so one token holder
  /// cannot take every member slot.
  final int maxConnectionsPerGroup;

  /// Most connections that have not passed the group token check yet. When
  /// full, a new connection evicts an older one instead of being refused.
  final int maxPendingConnections;

  /// Most of those connections from one source (an IPv6 /48).
  final int maxPendingPerSource;

  /// New connections allowed from one source (an IPv6 /48) per 10 seconds.
  final int maxAcceptsPerSourcePer10s;

  /// Seconds between two handshake attempts of one source (an IPv6 /48); 0
  /// turns pacing off. A refused attempt does not restart the wait.
  final int minSecondsBetweenHandshakesPerSource;

  /// Noise handshakes the relay starts per second over all sources.
  final int handshakesPerSecond;

  /// Noise handshakes the relay may start at once above that rate.
  final int handshakeBurst;

  /// Close a connection that has not passed the group token check this long
  /// after it was accepted, however many frames it sends (slowloris).
  final Duration handshakeDeadline;

  /// Close when no frame arrives for this long while a session is open.
  final Duration idleFrameTimeout;

  /// Per-group log byte bound with oldest-first eviction (FR-107). Each file
  /// counts at its disk cost, its size rounded up to whole 4 KiB blocks
  /// (`GroupLog.diskCost`), so the default holds about 262 000 small files.
  final int logBytesLimit;

  /// Members allowed per group token (FR-107; default covers a personal
  /// device fleet with slack).
  final int memberCountLimit;

  /// Persist cursors after this many acks.
  final int cursorFlushEvery;

  /// Mark a group dormant after this long without a completed session
  /// (FR-110).
  final Duration dormantAfter;

  /// Reclaim dormant group storage after this long (FR-110).
  final Duration reclaimAfter;

  /// Total lifetime of one connection however active it is (FR-103).
  final Duration sessionDeadline;

  /// Most envelopes one session may push (FR-103 per-session ingest cap).
  final int maxIngestEnvelopesPerSession;

  /// Most envelope and manifest bytes one session may push.
  final int maxIngestBytesPerSession;

  /// Most manifests one session may offer that the log does not hold yet,
  /// stored or dropped, since each costs a coverage check. The batch that
  /// would pass it ends the session and changes no file.
  final int maxIngestManifestsPerSession;

  /// Most manifests one origin holds. An author signs at least one manifest
  /// in each session that carries its own changes. A manifest past this is
  /// stored only when it is the only cover of a held envelope.
  final int maxManifestsPerOrigin;

  /// Most stored manifests that may cover one seq. One valid manifest
  /// verifies a seq, so the first ones stored win and a manifest that would
  /// pass this is not stored.
  final int maxManifestsCoveringSeq;

  /// Most ranges in one origin's covered or lost set, since every range costs
  /// time on each change. An author's covered set fragments when newer versions
  /// of its cells arrive ahead of the upload; frames that would pass this are
  /// left for later, and a batch that passes it even so is refused.
  final int maxRangesPerSeqSet;

  /// Most ranges over all covered and lost sets of one group.
  final int maxRangesPerGroup;

  /// Source addresses remembered for handshake pacing; older entries are
  /// dropped beyond this.
  final int maxTrackedSources;

  /// Reverse proxies whose `X-Forwarded-For` the relay reads to tell clients
  /// apart for the per-source limits. Empty by default: every connection then
  /// counts against its TCP peer address and the header is never read.
  final List<ProxyRange> trustedProxies;
}

/// The relay's credentials, loaded once at startup.
///
/// The token file holds one 256-bit hex token per line, each token one sync
/// group. The static key pair is generated on first start and persisted so
/// the fingerprint in the invitations stays valid across restarts (FR-121).
final class RelayCredentials {
  RelayCredentials({required this.staticKeyHex, required Set<String> tokens})
      : assert(tokens.isNotEmpty, 'at least one token required'),
        tokens = tokens.map((t) => t.trim().toLowerCase()).toSet();

  /// X25519 static private key, 32 bytes hex. Generated by `--gen-key`.
  final String staticKeyHex;

  /// Valid group tokens (hex, 32 bytes each).
  final Set<String> tokens;

  /// Constant-time membership test for [token] (FR-103).
  bool acceptsToken(Uint8List token) {
    if (token.length != 32) return false;
    final candidate = _hexEncode(token);
    var matched = false;
    for (final known in tokens) {
      // Compare against every token in constant time so timing does not reveal
      // which one matched, but correctly track if any token matched.
      var d = 0;
      final len = known.length < candidate.length ? known.length : candidate.length;
      for (var i = 0; i < len; i++) {
        d |= known.codeUnitAt(i) ^ candidate.codeUnitAt(i);
      }
      if (known.length != candidate.length) {
        d |= 1;
      }
      if (d == 0) {
        matched = true;
      }
    }
    return matched;
  }
}

String _hexEncode(Uint8List bytes) {
  const digits = '0123456789abcdef';
  final out = StringBuffer();
  for (final b in bytes) {
    out
      ..write(digits[(b >> 4) & 0xF])
      ..write(digits[b & 0xF]);
  }
  return out.toString();
}
