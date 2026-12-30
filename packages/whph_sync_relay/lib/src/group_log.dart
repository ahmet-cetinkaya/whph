import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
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
    _loadRegistrations();
    _scanLog();
  }

  final Directory directory;
  final RelayConfig config;

  static const _metaFileName = 'meta.json';
  static const _membersFileName = 'members.json';
  static const _indexFileName = 'index.json';
  static const _registrationsFileName = 'registrations.json';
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

  /// Origin registrations one group keeps and passes on. They are signed by
  /// the members, so the relay stores them without verifying them.
  static const maxRegistrations = 4096;

  /// Most gap ranges one `RelayGap` message reports.
  static const maxGapRanges = 1024;

  /// The file system block a log file is charged in.
  static const diskBlockBytes = 4096;

  /// What a file of [length] bytes costs against [RelayConfig.logBytesLimit]:
  /// whole blocks, at least one. Many small files then cannot take more disk
  /// than the limit allows.
  static int diskCost(int length) => math.max(1, (length + diskBlockBytes - 1) ~/ diskBlockBytes) * diskBlockBytes;

  Map<String, int> _evictedPerMember = {};
  DateTime? _lastCompletedSession;
  late DateTime _createdAt;
  bool _dormantNoted = false;

  Map<String, _Member> _members = {};
  final Map<OriginId, _OriginState> _origins = {};
  final Map<String, OriginRegistration> _registrations = {};
  int _chargedBytes = 0;
  int _insertionCounter = 0;
  int _acksSinceFlush = 0;
  bool _membersChanged = false;
  bool _indexDirty = false;

  /// Set when the cap forced an eviction or refused a re-push; while it is on
  /// the relay asks authors for no re-push. Off again below half the cap.
  bool _capPressure = false;

  /// Files of [discardUnservable] that [commitDiscards] deletes, by path.
  final _discarded = <String, File>{};

  /// Whether [memberId] may join: non-empty, bounded, no control characters.
  static bool isValidMemberId(String memberId) {
    if (memberId.isEmpty || utf8.encode(memberId).length > maxMemberIdBytes) return false;
    return !memberId.runes.any((r) => r < 0x20 || r == 0x7f);
  }

  Directory get _logRoot => Directory('${directory.path}/$_logDirName');

  DateTime? get lastCompletedSession => _lastCompletedSession;

  /// What the log's files cost against [RelayConfig.logBytesLimit] (see [diskCost]).
  int get chargedBytes => _chargedBytes;

  /// Newest sign of life: a completed session or a member connecting. A
  /// group without either, such as one whose pins were all collected before
  /// any session completed, counts from its creation (D15).
  DateTime get _lastActivity {
    var newest = _lastCompletedSession;
    for (final member in _members.values) {
      if (newest == null || member.lastSeen.isAfter(newest)) newest = member.lastSeen;
    }
    return newest ?? _createdAt;
  }

  bool get isDormant => DateTime.now().difference(_lastActivity) > config.dormantAfter;

  bool get isReclaimable => DateTime.now().difference(_lastActivity) > config.reclaimAfter;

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
    _members[memberId] = _Member(clientStaticHex, DateTime.now(), _startingCursors(), _startingCursors());
    _writeMembers();
    return true;
  }

  List<String> memberIds() => _members.keys.toList();

  /// Highest seq of [origin] the member holds contiguously; 0 when unknown.
  int cursorOf(String memberId, OriginId origin) => _members[memberId]?.cursors[_hex(origin)] ?? 0;

  /// Highest seq of [origin] the relay served to the member and the member
  /// acked; serving resumes here, so nothing is re-served.
  int deliveredOf(String memberId, OriginId origin) => _members[memberId]?.delivered[_hex(origin)] ?? 0;

  /// Changes whenever the member's delivery position is moved back, so an
  /// ack from an older session cannot undo that.
  int generationOf(String memberId) => _members[memberId]?.generation ?? 0;

  /// Whether the relay lost any seq of [origin] inside `[from, to]`.
  bool hasLost(OriginId origin, int from, int to) => _origins[origin]?.lost.intersects(from, to) ?? false;

  /// Origins in which [memberId] lacks data the relay lost (relay-gap status
  /// until an author re-pushes it or the member syncs by LAN).
  List<OriginId> gapOrigins(String memberId) => [
        for (final entry in _origins.entries)
          if (_isLagging(entry.value, cursorOf(memberId, entry.key))) entry.key,
      ];

  /// The lost ranges `(from, to]` the member lacks, per origin (relay-gap
  /// status). At most [maxGapRanges] ranges are reported.
  Map<OriginId, List<(int, int)>> gapFor(String memberId) {
    final gap = <OriginId, List<(int, int)>>{};
    var budget = maxGapRanges;
    for (final entry in _origins.entries) {
      if (budget <= 0) break;
      final ranges = entry.value.lost.rangesAbove(cursorOf(memberId, entry.key)).take(budget).toList();
      if (ranges.isEmpty) continue;
      gap[entry.key] = [for (final (lo, hi) in ranges) (lo - 1, hi)];
      budget -= ranges.length;
    }
    return gap;
  }

  /// Takes the member's own claim of what it holds (its vector entry). A
  /// device may have received data by LAN, which raises the cursor over lost
  /// seqs. A claim below the cursor is believed too: the device lost or reset
  /// data, so the relay serves again what it still has and marks what it
  /// compacted away as lost. Origins the log does not know are ignored.
  void observeClientVector(String memberId, OriginId origin, int heldThrough) {
    final member = _members[memberId];
    final state = _origins[origin];
    if (member == null || state == null) return;
    final key = _hex(origin);
    final held = member.cursors[key] ?? 0;
    final delivered = member.delivered[key] ?? 0;
    final claim = heldThrough < topOf(origin) ? heldThrough : topOf(origin);
    if (claim >= held) {
      if (claim == held) return;
      member.cursors[key] = claim;
      if (claim > delivered) member.delivered[key] = claim;
    } else {
      final firstStored = state.seqs.isEmpty ? topOf(origin) + 1 : state.seqs.first;
      final servedFrom = claim > firstStored - 1 ? claim : firstStored - 1;
      final compactedAway = delivered < servedFrom ? delivered : servedFrom;
      if (compactedAway > claim) {
        state.lost.addRange(claim + 1, compactedAway);
        _indexDirty = true;
        _writeIndexIfDirty();
      }
      member.cursors[key] = claim;
      member.delivered[key] = servedFrom;
      member.generation++;
    }
    _countAck();
  }

  /// Acknowledges delivered [seqs] (ascending) of [origin] for [memberId]. The
  /// held cursor moves only across seqs that are not lost, so data the relay
  /// no longer has is never skipped silently. The delivery position moves to
  /// the last acked seq, unless the ack belongs to a session older than the
  /// last time that position was moved back ([generation]).
  void acknowledge(String memberId, OriginId origin, List<int> seqs, {int? generation}) {
    final member = _members[memberId];
    final state = _origins[origin];
    if (member == null || state == null || seqs.isEmpty) return;
    final key = _hex(origin);
    var held = member.cursors[key] ?? 0;
    for (final seq in seqs) {
      if (seq <= held) continue;
      if (state.lost.intersects(held + 1, seq - 1)) break;
      held = seq;
    }
    var changed = held != (member.cursors[key] ?? 0);
    member.cursors[key] = held;
    if (generation == null || generation == member.generation) {
      final delivered = member.delivered[key] ?? 0;
      final last = seqs.last > held ? seqs.last : held;
      if (last > delivered) {
        member.delivered[key] = last;
        changed = true;
      }
    }
    if (changed) _countAck();
  }

  /// Writes members.json when a member changed since it was last written.
  void flushCursors() {
    if (_membersChanged) _writeMembers();
  }

  // --- coverage and the relay vector ---------------------------------------------

  /// Highest seq up to which the relay's coverage of [origin] is contiguous.
  int topOf(OriginId origin) => _origins[origin]?.covered.contiguousFromOne ?? 0;

  /// Relay vector: coverage top per origin. While the log has room it is
  /// lowered to just below the lowest lost seq an active member lacks, so that
  /// authors re-push it. Under cap pressure the relay would refuse that
  /// re-push, so it asks for nothing.
  Map<OriginId, int> relayVector() {
    final vector = <OriginId, int>{};
    for (final entry in _origins.entries) {
      var advertised = topOf(entry.key);
      if (!_capPressure) {
        for (final member in _members.values.where(_isActive)) {
          final lowestLost = entry.value.lost.firstAbove(member.cursors[_hex(entry.key)] ?? 0);
          if (lowestLost != null && lowestLost - 1 < advertised) advertised = lowestLost - 1;
        }
      }
      vector[entry.key] = advertised;
    }
    return vector;
  }

  /// The relay's top per origin now. A session takes this snapshot with its
  /// vector exchange so envelopes the member pushes afterwards are not served
  /// back to it.
  Map<OriginId, int> tops() => {for (final origin in _origins.keys) origin: topOf(origin)};

  /// Seqs above the member's delivery position that the relay can serve now,
  /// ascending: stored and inside contiguous coverage. With [upTo], only
  /// origins in it and seqs up to its value.
  Iterable<(OriginId, int)> pendingFor(String memberId, {Map<OriginId, int>? upTo}) sync* {
    for (final origin in _origins.keys.toList()) {
      if (upTo != null && !upTo.containsKey(origin)) continue;
      final top = upTo == null ? topOf(origin) : math.min(topOf(origin), upTo[origin]!);
      final cursor = deliveredOf(memberId, origin);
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
    _checkSeq(seq);
    final stored = _store(origin, seq, frame, refillsAllowed: true);
    _evictOldestIfNeeded();
    return stored;
  }

  /// Stores one envelope as [store] does, without evicting. A re-push of a
  /// lost seq is stored only when [refillsAllowed] and the log has room for it.
  bool _store(OriginId origin, int seq, Uint8List frame, {required bool refillsAllowed}) {
    final state = _stateFor(origin);
    if (state.entries.containsKey(seq)) return false;
    if (state.isSettled(seq)) return false;
    // A re-push of lost data is stored only while the cap has room; if it
    // evicted the oldest data again the two would trade places forever and the
    // lagging member would never settle. Otherwise the member keeps its gap
    // status until it syncs by LAN.
    final refill = state.lost.contains(seq);
    if (refill && (!refillsAllowed || _chargedBytes + diskCost(frame.length) > config.logBytesLimit)) {
      _capPressure = true;
      return false;
    }

    final file = _envelopeFile(origin, seq);
    _discarded.remove(file.path);
    _writeAtomic(file, frame);
    state.entries[seq] = _Entry(file, frame.length, ++_insertionCounter);
    _insertSorted(state.seqs, seq);
    state.markStored(seq);
    if (refill) _rewindDeliveryBelow(origin, seq);
    _chargedBytes += diskCost(frame.length);
    _indexDirty = true;
    return true;
  }

  /// A lost seq was filled: members that lack it must be served from just
  /// below it again, even if their delivery position passed it.
  void _rewindDeliveryBelow(OriginId origin, int seq) {
    final key = _hex(origin);
    var moved = false;
    for (final member in _members.values) {
      if ((member.cursors[key] ?? 0) >= seq || (member.delivered[key] ?? 0) < seq) continue;
      member.delivered[key] = seq - 1;
      member.generation++;
      moved = true;
    }
    if (moved) _writeMembers();
  }

  /// Records that the author declared `(from, to]` of [origin] in a batch that
  /// carried envelopes for [present] (see [_OriginState.declare]).
  void declareCoverage(OriginId origin, int from, int to, {Iterable<int> present = const []}) {
    if (_stateFor(origin).declare(from, to, present)) _indexDirty = true;
  }

  /// Tries one pushed batch, its envelopes [frames] in order, its declared
  /// [ranges] and its new [manifests], on copies of the sets it touches. It
  /// writes nothing, so a refused batch leaves the log as it was. Throws
  /// [ArgumentError] for a seq outside 1..2^53-1, [OriginCapExceeded] for an
  /// origin past the cap, and [RangeCapExceeded] when the batch would grow a
  /// seq set or the group past a range cap even without its scattered frames.
  ///
  /// An author pushes the newer version of a cell early, far above the one it
  /// replaces, and pushes it again when its upload gets there. When keeping
  /// those frames would pass a range cap, the plan leaves them and the ranges
  /// around them out, so a long history of edits never locks its author out.
  ///
  /// The batch's re-pushes of lost seqs are all stored or all refused: stored
  /// only when every envelope and manifest the batch adds fits under the byte
  /// limit together. One answer for the batch lets the trial and [storeBatch]
  /// reach the same sets, and the envelopes of a refill never cause an
  /// eviction. A refusal stops the relay asking for re-pushes.
  BatchPlan planBatch(List<PushedFrame> frames, Map<OriginId, List<SeqRange>> ranges,
      {List<PushedManifest> manifests = const []}) {
    final pushedSeqs = _seqsByOrigin(frames);
    // Read before the first trial: a refused re-push moves this vector.
    final asked = relayVector();
    try {
      return _tryBatch(frames, pushedSeqs, ranges, manifests);
    } on RangeCapExceeded {
      final reachable = _withinReach(frames, ranges, asked);
      return _tryBatch(reachable.frames, pushedSeqs, reachable.ranges, _covering(manifests, reachable.frames));
    }
  }

  /// The [manifests] that cover one of [frames]. The author sends the others
  /// again with the frames they cover.
  static List<PushedManifest> _covering(List<PushedManifest> manifests, List<PushedFrame> frames) => [
        for (final manifest in manifests)
          if (frames.any((f) => f.origin == manifest.origin && f.seq > manifest.from && f.seq <= manifest.to)) manifest,
      ];

  /// The part of the batch up to the seq where its [ranges] and [frames]
  /// continue, without a gap, the vector [asked] of authors. The ranges are
  /// cut there too: a declaration above it would mark a frame that is left
  /// out as held, and its author would never send it again.
  static ({List<PushedFrame> frames, Map<OriginId, List<SeqRange>> ranges}) _withinReach(
      List<PushedFrame> frames, Map<OriginId, List<SeqRange>> ranges, Map<OriginId, int> asked) {
    int byStart(SeqRange a, SeqRange b) => a.from.compareTo(b.from);
    final reach = <OriginId, int>{};
    for (final MapEntry(key: origin, value: seqs) in _seqsByOrigin(frames).entries) {
      final spans = [...?ranges[origin], for (final seq in seqs) SeqRange(seq - 1, seq)]..sort(byStart);
      var end = asked[origin] ?? 0;
      for (final span in spans) {
        if (span.from <= end) end = math.max(end, span.to);
      }
      reach[origin] = end;
    }
    return (
      frames: [
        for (final pushed in frames)
          if (pushed.seq <= reach[pushed.origin]!) pushed,
      ],
      ranges: {
        for (final MapEntry(key: origin, value: end) in reach.entries)
          origin: [
            for (final range in [...?ranges[origin]]..sort(byStart))
              if (range.from < end) SeqRange(range.from, math.min(range.to, end)),
          ],
      },
    );
  }

  /// [planBatch] for a batch that stores [frames] and whose ranges are cut at
  /// the highest of [pushedSeqs], the seqs the author sent.
  BatchPlan _tryBatch(List<PushedFrame> frames, Map<OriginId, List<int>> pushedSeqs,
      Map<OriginId, List<SeqRange>> ranges, List<PushedManifest> manifests) {
    final trial = <OriginId, _OriginState>{};
    _OriginState trialStateOf(OriginId origin) => trial.putIfAbsent(origin, () {
          final current = _origins[origin];
          if (current != null) return current.copyRanges();
          final newOrigins = trial.keys.where((key) => !_origins.containsKey(key)).length;
          if (_origins.length + newOrigins >= maxOrigins) throw OriginCapExceeded(_origins.length);
          return _OriginState();
        });

    final arriving = <PushedFrame>[];
    var storedBytes = manifests.fold(0, (sum, manifest) => sum + diskCost(manifest.bytes.length));
    final refills = <PushedFrame>[];
    for (final pushed in frames) {
      _checkSeq(pushed.seq);
      final state = trialStateOf(pushed.origin);
      final held = _origins[pushed.origin]?.entries.containsKey(pushed.seq) ?? false;
      if (held || state.isSettled(pushed.seq)) continue;
      storedBytes += diskCost(pushed.frame.length);
      if (state.lost.contains(pushed.seq)) {
        refills.add(pushed);
        continue;
      }
      state.markStored(pushed.seq);
      arriving.add(pushed);
    }
    final refillsStored = refills.isNotEmpty && _chargedBytes + storedBytes <= config.logBytesLimit;
    if (refillsStored) {
      for (final refill in refills) {
        trialStateOf(refill.origin).markStored(refill.seq);
      }
      arriving.addAll(refills);
    } else if (refills.isNotEmpty) {
      _capPressure = true;
    }
    _declare(pushedSeqs, ranges, trialStateOf);
    _checkRangeCaps(trial);
    return BatchPlan._(frames, pushedSeqs, ranges, manifests, arriving, refillsStored: refillsStored);
  }

  /// Writes a batch that [planBatch] tried, with nothing stored in between:
  /// its manifests, its envelopes, its declared ranges, then the evictions
  /// it needs. Returns how many manifests were dropped (see [storeManifest]).
  ///
  /// The manifests come first: every receiver refuses an envelope without one,
  /// so a kill or a full disk must not leave that behind. A manifest whose
  /// envelope never arrived is pruned at the next compaction.
  ///
  /// The log may pass its byte limit by one batch until the evictions run.
  /// Evicting only after the declare means the batch's declared holes are
  /// covered, so seqs the batch itself loses join one lost range instead of
  /// one range each. A held seq the batch declared superseded is not lost
  /// when it is evicted: the author said it carries nothing to sync.
  int storeBatch(BatchPlan plan) {
    final arriving = {for (final entry in _seqsByOrigin(plan._arriving).entries) entry.key: entry.value.toSet()};
    var dropped = 0;
    for (final pushed in plan._manifests) {
      final outcome =
          _addManifest(pushed.origin, pushed.from, pushed.to, pushed.bytes, arriving: arriving[pushed.origin]);
      if (outcome == ManifestOutcome.dropped) dropped++;
    }
    for (final pushed in plan.frames) {
      _store(pushed.origin, pushed.seq, pushed.frame, refillsAllowed: plan._refillsStored);
    }
    final declared = _declare(plan._seqsByOrigin, plan._ranges, _stateFor);
    if (declared.changed) _indexDirty = true;
    _evictOldestIfNeeded(supersededByBatch: declared.superseded);
    return dropped;
  }

  static Map<OriginId, List<int>> _seqsByOrigin(List<PushedFrame> frames) {
    final seqs = <OriginId, List<int>>{};
    for (final pushed in frames) {
      seqs.putIfAbsent(pushed.origin, () => []).add(pushed.seq);
    }
    return seqs;
  }

  static void _checkSeq(int seq) {
    if (seq < 1 || seq > maxSeq) throw ArgumentError.value(seq, 'seq', 'outside 1..2^53-1');
  }

  /// Throws [RangeCapExceeded] when the [trial] sets would grow a seq set or
  /// the group past a range cap.
  void _checkRangeCaps(Map<OriginId, _OriginState> trial) {
    final groupBefore = _origins.values.fold(0, (sum, state) => sum + state.rangeCount);
    var groupAfter = groupBefore;
    for (final MapEntry(key: origin, value: tried) in trial.entries) {
      final current = _origins[origin];
      _checkRangeCap(current?.covered.rangeCount ?? 0, tried.covered.rangeCount, config.maxRangesPerSeqSet);
      _checkRangeCap(current?.lost.rangeCount ?? 0, tried.lost.rangeCount, config.maxRangesPerSeqSet);
      groupAfter += tried.rangeCount - (current?.rangeCount ?? 0);
      // The first range of a set is not fragmentation: counting it would refuse
      // a new origin for good once others filled the group's cap.
      groupAfter -= _startedSets(current?.covered, tried.covered) + _startedSets(current?.lost, tried.lost);
    }
    _checkRangeCap(groupBefore, groupAfter, config.maxRangesPerGroup);
  }

  static int _startedSets(SeqSet? before, SeqSet after) => (before?.isEmpty ?? true) && !after.isEmpty ? 1 : 0;

  /// A count already above [cap] may stay there or shrink, so a group whose
  /// index loaded over a cap is not refused every batch.
  static void _checkRangeCap(int before, int after, int cap) {
    if (after > cap && after > before) throw RangeCapExceeded(after, cap);
  }

  /// Applies the declared [ranges] of one batch to the sets that [stateOf]
  /// gives. A range counts only if it starts at or below the origin's current
  /// top (it cannot leave an undeclared hole behind it) and it is cut at the
  /// highest envelope the batch carries for that origin, so a declaration
  /// cannot claim more than the data pushed. Returns whether a set changed,
  /// and per origin the seqs the applied ranges declared superseded: inside
  /// them and not pushed.
  static ({bool changed, Map<OriginId, SeqSet> superseded}) _declare(Map<OriginId, List<int>> pushed,
      Map<OriginId, List<SeqRange>> ranges, _OriginState Function(OriginId origin) stateOf) {
    var changed = false;
    final superseded = <OriginId, SeqSet>{};
    for (final MapEntry(key: origin, value: declared) in ranges.entries) {
      final seqs = pushed[origin];
      if (seqs == null) continue;
      final highest = seqs.reduce(math.max);
      final holes = SeqSet();
      for (final range in declared) {
        final state = stateOf(origin);
        if (range.from > state.covered.contiguousFromOne) continue;
        final to = math.min(range.to, highest);
        if (to <= range.from) continue;
        changed = state.declare(range.from, to, seqs) || changed;
        holes.addRange(range.from + 1, to);
      }
      seqs.forEach(holes.remove);
      superseded[origin] = holes;
    }
    return (changed: changed, superseded: superseded);
  }

  /// Stores one author-signed manifest, keyed by its declared range. First
  /// write wins: a range already stored is kept. A manifest is dropped when a
  /// seq it covers already has [RelayConfig.maxManifestsCoveringSeq] covers,
  /// or when its origin holds [RelayConfig.maxManifestsPerOrigin]; but never
  /// when it is the only cover of a held envelope. Receivers refuse an
  /// envelope without a manifest, and the author never pushes it again.
  ManifestOutcome storeManifest(OriginId origin, int from, int to, Uint8List bytes) {
    final outcome = _addManifest(origin, from, to, bytes);
    _evictOldestIfNeeded();
    return outcome;
  }

  /// [storeManifest] without the eviction, for a batch whose envelopes of the
  /// seqs [arriving] are written next.
  ManifestOutcome _addManifest(OriginId origin, int from, int to, Uint8List bytes, {Set<int>? arriving}) {
    if (from < 0 || to <= from || to - from > SyncLimits.maxBatchChanges) {
      throw ArgumentError('invalid manifest range ($from, $to]');
    }
    final state = _stateFor(origin);
    if (state.manifests.containsKey((from, to))) return ManifestOutcome.alreadyStored;
    final depths = _coverDepths(state.manifests.values, from, to);
    final overCap = state.manifests.length >= config.maxManifestsPerOrigin ||
        depths.any((depth) => depth >= config.maxManifestsCoveringSeq);
    if (overCap && !_coversBareEnvelope(state, from, depths, arriving ?? const {})) {
      return ManifestOutcome.dropped;
    }
    final file = File('${_originDir(origin).path}/${_seqName(from)}-${_seqName(to)}$_manifestSuffix');
    _writeAtomic(file, bytes);
    state.manifests[(from, to)] = _ManifestRef(from, to, file, bytes.length);
    _chargedBytes += diskCost(bytes.length);
    return ManifestOutcome.stored;
  }

  /// Whether the log holds the manifest of [origin] for `(from, to]`.
  bool holdsManifest(OriginId origin, int from, int to) => _origins[origin]?.manifests.containsKey((from, to)) ?? false;

  /// How many of [manifests] cover each seq of `(from, to]`, in seq order.
  /// One pass with a step at each covered run's ends, no sort.
  static List<int> _coverDepths(Iterable<_ManifestRef> manifests, int from, int to) {
    final steps = List<int>.filled(to - from + 1, 0);
    for (final manifest in manifests) {
      final lo = math.max(manifest.from, from);
      final hi = math.min(manifest.to, to);
      if (lo >= hi) continue;
      // Covers seqs lo + 1 to hi, which sit at index lo - from to hi - from - 1.
      steps[lo - from]++;
      steps[hi - from]--;
    }
    final depths = List<int>.filled(to - from, 0);
    var depth = 0;
    for (var index = 0; index < depths.length; index++) {
      depth += steps[index];
      depths[index] = depth;
    }
    return depths;
  }

  /// Whether a seq of `(from, from + depths.length]` that no manifest covers
  /// in [depths] has its envelope held in [state] or among [arriving].
  static bool _coversBareEnvelope(_OriginState state, int from, List<int> depths, Set<int> arriving) {
    for (var index = 0; index < depths.length; index++) {
      final seq = from + 1 + index;
      if (depths[index] == 0 && (state.entries.containsKey(seq) || arriving.contains(seq))) return true;
    }
    return false;
  }

  /// Stored manifests of [origin] whose range contains [seq].
  List<ManifestRef> manifestsCovering(OriginId origin, int seq) => [
        for (final m in _origins[origin]?.manifests.values ?? const <_ManifestRef>[])
          if (seq > m.from && seq <= m.to) ManifestRef(origin, m.from, m.to, m.size),
      ];

  Uint8List? readManifest(ManifestRef ref) {
    final stored = _origins[ref.origin]?.manifests[(ref.from, ref.to)];
    return stored == null ? null : _readOrNull(stored.file);
  }

  /// Seqs of [origin] whose envelope the log holds, ascending.
  List<int> heldSeqs(OriginId origin) => List.unmodifiable(_origins[origin]?.seqs ?? const <int>[]);

  /// The stored frame for [seq], or null if it is gone.
  Uint8List? readEnvelope(OriginId origin, int seq) {
    final entry = _origins[origin]?.entries[seq];
    return entry == null ? null : _readOrNull(entry.file);
  }

  /// Takes an envelope that cannot be served, because its file is unreadable
  /// or no manifest covers it, out of the log and marks it lost, so authors
  /// re-push it. [commitDiscards] must follow.
  void discardUnservable(OriginId origin, int seq) {
    final state = _origins[origin];
    final entry = state == null ? null : _forget(state, seq);
    if (state == null || entry == null) return;
    state.lost.add(seq);
    _indexDirty = true;
    _discarded[entry.file.path] = entry.file;
  }

  /// Persists the lost marks of the discarded envelopes, then deletes their
  /// files, with one index write for all of them.
  void commitDiscards() {
    if (_discarded.isEmpty) return;
    // Taken out first: after a failed write a re-push may reuse one of these paths.
    final files = [..._discarded.values];
    _discarded.clear();
    _writeIndexIfDirty();
    files.forEach(_deleteFile);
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
    _membersChanged = true;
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
    if (_chargedBytes <= config.logBytesLimit ~/ 2) _capPressure = false;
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

  /// Moves the group's creation and every member's last visit back by [age].
  void backdateCreationForTest(Duration age) {
    final stamp = DateTime.now().subtract(age);
    _createdAt = stamp;
    for (final member in _members.values) {
      member.lastSeen = stamp;
    }
    _writeMeta();
    _writeMembers();
  }

  void backdateLastSessionForTest(Duration age) {
    final stamp = DateTime.now().subtract(age);
    _lastCompletedSession = stamp;
    for (final member in _members.values) {
      member.lastSeen = stamp;
    }
    _membersChanged = true;
    _writeMeta();
  }

  // --- internals -----------------------------------------------------------------

  void _compactOrigin(OriginId origin, List<_Member> active) {
    final state = _origins[origin]!;
    final key = _hex(origin);
    final passedByActive = active.map((m) => m.delivered[key] ?? 0).reduce((a, b) => a < b ? a : b);
    final doomed = state.seqs.where((s) => s <= passedByActive).toList();
    if (doomed.isNotEmpty) {
      // A dormant member that lacks what is compacted now is behind a lost
      // range: it must not skip it silently when it returns (FR-106).
      final sleepers = _members.values.where((m) => !_isActive(m)).map((m) => m.delivered[key] ?? 0);
      final lowestSleeper = sleepers.isEmpty ? null : sleepers.reduce((a, b) => a < b ? a : b);
      if (lowestSleeper != null && lowestSleeper < doomed.last) state.lost.addRange(lowestSleeper + 1, doomed.last);
      _indexDirty = true;
      _writeIndexIfDirty();
      for (final seq in doomed) {
        _removeEnvelope(origin, seq);
      }
    }
    _pruneLost(state, key);
  }

  /// Forgets lost ranges that no pinned member lacks any more. Dormant members
  /// count: a returning sleeper must still see its gap.
  void _pruneLost(_OriginState state, String key) {
    if (state.lost.isEmpty || _members.isEmpty) return;
    final lowestHeld = _members.values.map((m) => m.cursors[key] ?? 0).reduce((a, b) => a < b ? a : b);
    if (lowestHeld > 0 && state.lost.intersects(1, lowestHeld)) {
      state.lost.removeRange(1, lowestHeld);
      _indexDirty = true;
    }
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
    _membersChanged = true;
    _acksSinceFlush++;
    if (_acksSinceFlush >= config.cursorFlushEvery) flushCursors();
  }

  _OriginState _stateFor(OriginId origin) {
    final existing = _origins[origin];
    if (existing != null) return existing;
    if (_origins.length >= maxOrigins) throw OriginCapExceeded(_origins.length);
    return _origins[origin] = _OriginState();
  }

  _Entry? _forget(_OriginState state, int seq) {
    final entry = state.entries.remove(seq);
    if (entry == null) return null;
    state.seqs.remove(seq);
    _chargedBytes -= diskCost(entry.size);
    return entry;
  }

  static void _deleteFile(File file) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // Already gone; the in-memory index is what serves requests.
    }
  }

  void _removeEnvelope(OriginId origin, int seq) {
    final state = _origins[origin];
    final entry = state == null ? null : _forget(state, seq);
    if (entry != null) _deleteFile(entry.file);
  }

  void _pruneManifests() {
    for (final state in _origins.values) {
      state.manifests.removeWhere((_, m) {
        if (_hasSeqIn(state.seqs, m.from, m.to)) return false;
        _chargedBytes -= diskCost(m.size);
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
  void _evictOldestIfNeeded({Map<OriginId, SeqSet> supersededByBatch = const {}}) {
    if (_chargedBytes <= config.logBytesLimit) return;
    _pruneManifests();
    final doomed = <File>[];
    while (_chargedBytes > config.logBytesLimit) {
      final victim = _oldestOrigin();
      if (victim == null) break;
      final state = _origins[victim]!;
      final seq = state.seqs.first;
      for (final entry in _members.entries) {
        if ((entry.value.cursors[_hex(victim)] ?? 0) < seq) {
          _evictedPerMember[entry.key] = (_evictedPerMember[entry.key] ?? 0) + 1;
        }
      }
      doomed.add(_forget(state, seq)!.file);
      // The batch being stored declared this seq superseded: nothing is missing.
      if (supersededByBatch[victim]?.contains(seq) ?? false) continue;
      // Declared seqs between the highest lost one and the victim carry no
      // data, so they join its lost range and lost stays one range per run of
      // declared seqs. Seqs never declared stay out: their refill would be
      // refused under cap pressure.
      state.lost
        ..addOverlap(state.covered, state.lost.highestBelow(seq) + 1, seq)
        ..add(seq);
    }
    if (doomed.isEmpty) return;
    _capPressure = true;
    // The lost marks reach the disk before the files go: a crash in between
    // leaves a file that is refilled at startup, never a silent loss.
    _indexDirty = true;
    _writeIndexIfDirty();
    doomed.forEach(_deleteFile);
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
    _chargedBytes = 0;
    for (final member in _members.values) {
      member.cursors.clear();
      member.delivered.clear();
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
    DateTime? created;
    if (file.existsSync()) {
      try {
        final meta = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
        final last = meta['last_completed_session'] as String?;
        if (last != null) _lastCompletedSession = DateTime.parse(last);
        _dormantNoted = (meta['dormant_noted'] as bool?) ?? false;
        final createdText = meta['created_at'] as String?;
        if (createdText != null) created = DateTime.parse(createdText);
      } on Object {
        throw StateError('meta.json in ${directory.path} is unreadable');
      }
    }
    _createdAt = created ?? DateTime.now();
    // A new group, or one from before creation was recorded, keeps this time
    // across restarts, so its reclaim clock is not reset by each one (D15).
    if (created == null) _writeMeta();
  }

  void _writeMeta() {
    _writeAtomic(
      File('${directory.path}/$_metaFileName'),
      utf8.encode(jsonEncode({
        'last_completed_session': _lastCompletedSession?.toIso8601String(),
        'dormant_noted': _dormantNoted,
        'created_at': _createdAt.toIso8601String(),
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
    // Set first, so a write that throws is retried by the next flush.
    _membersChanged = true;
    _writeAtomic(
      File('${directory.path}/$_membersFileName'),
      utf8.encode(jsonEncode({for (final e in _members.entries) e.key: e.value.toJson()})),
    );
    _membersChanged = false;
    _acksSinceFlush = 0;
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
        _origins[OriginId(bytes)] =
            _OriginState(covered: SeqSet.fromJson(value['covered']), lost: SeqSet.fromJson(value['lost']));
      }
    } on Object {
      throw StateError('index.json in ${directory.path} is unreadable');
    }
  }

  /// Whether a seq set or the whole group is over its range cap, for example
  /// after an index written under higher caps. Such a group still loads and
  /// serves, so it is never bricked by its own index.
  bool get isOverRangeCap {
    final perSetCap = config.maxRangesPerSeqSet;
    final setOverCap = _origins.values.any((s) => s.covered.rangeCount > perSetCap || s.lost.rangeCount > perSetCap);
    return setOverCap || _origins.values.fold(0, (sum, s) => sum + s.rangeCount) > config.maxRangesPerGroup;
  }

  /// The registrations the group's members pushed, in arrival order.
  List<OriginRegistration> get registrations => List.unmodifiable(_registrations.values);

  /// Keeps registrations not seen before, while the cap has room. Only an
  /// exact duplicate (same origin, member key, hlc and signature) is ignored,
  /// so a bad row for an origin never hides the real one. Returns how many
  /// were added and how many were dropped because the cap was reached.
  ({int added, int dropped}) addRegistrations(Iterable<OriginRegistration> entries) {
    var added = 0;
    var dropped = 0;
    for (final entry in entries) {
      final key = _registrationKey(entry);
      if (_registrations.containsKey(key)) continue;
      if (_registrations.length >= maxRegistrations) {
        dropped++;
        continue;
      }
      _registrations[key] = entry;
      added++;
    }
    if (added > 0) _writeRegistrations();
    return (added: added, dropped: dropped);
  }

  static String _registrationKey(OriginRegistration e) =>
      '${_hex(e.origin)}:${_hexOf(e.memberPub)}:${e.createdHlc}:${_hexOf(e.sig)}';

  void _loadRegistrations() {
    final file = File('${directory.path}/$_registrationsFileName');
    if (!file.existsSync()) return;
    try {
      for (final item in jsonDecode(file.readAsStringSync()) as List<Object?>) {
        final map = item as Map<String, Object?>;
        final entry = OriginRegistration(
          origin: OriginId(_bytesOf(map['o'] as String)),
          memberPub: _bytesOf(map['p'] as String),
          createdHlc: map['h'] as int,
          sig: _bytesOf(map['s'] as String),
        );
        _registrations[_registrationKey(entry)] = entry;
      }
    } on Object {
      throw StateError('registrations.json in ${directory.path} is unreadable');
    }
  }

  void _writeRegistrations() {
    _writeAtomic(
      File('${directory.path}/$_registrationsFileName'),
      utf8.encode(jsonEncode([
        for (final e in _registrations.values)
          {'o': _hex(e.origin), 'p': _hexOf(e.memberPub), 'h': e.createdHlc, 's': _hexOf(e.sig)},
      ])),
    );
  }

  void _writeIndexIfDirty() {
    if (!_indexDirty) return;
    _writeAtomic(
      File('${directory.path}/$_indexFileName'),
      utf8.encode(jsonEncode({
        for (final entry in _origins.entries)
          _hex(entry.key): {'covered': entry.value.covered.toJson(), 'lost': entry.value.lost.toJson()},
      })),
    );
    // Cleared only now, so a write that throws is retried by the next one.
    _indexDirty = false;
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
    _repairAfterCrash();
    _capPressure = _chargedBytes > config.logBytesLimit ~/ 2;
    _writeIndexIfDirty();
  }

  /// A seq that has both a file and a lost mark was refilled or its eviction
  /// was interrupted: keep the file, drop the mark, rewind members that lack it.
  void _repairAfterCrash() {
    for (final entry in _origins.entries) {
      for (final seq in entry.value.seqs.where(entry.value.lost.contains).toList()) {
        entry.value.lost.remove(seq);
        _rewindDeliveryBelow(entry.key, seq);
        _indexDirty = true;
      }
    }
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
      _chargedBytes += diskCost(size);
    } else if (name.endsWith(_manifestSuffix)) {
      final parts = name.substring(0, name.length - _manifestSuffix.length).split('-');
      final from = parts.length == 2 ? int.tryParse(parts[0]) : null;
      final to = parts.length == 2 ? int.tryParse(parts[1]) : null;
      if (from == null || to == null) return;
      final size = file.lengthSync();
      state.manifests[(from, to)] = _ManifestRef(from, to, file, size);
      _chargedBytes += diskCost(size);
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

  static String _hexOf(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List _bytesOf(String hex) =>
      Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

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

/// One envelope of a pushed batch and its encoded frame.
typedef PushedFrame = ({OriginId origin, int seq, Uint8List frame});

/// One manifest of a pushed batch, its declared range `(from, to]` and its
/// encoded bytes.
typedef PushedManifest = ({OriginId origin, int from, int to, Uint8List bytes});

/// A pushed batch that [GroupLog.planBatch] tried and [GroupLog.storeBatch]
/// writes.
final class BatchPlan {
  BatchPlan._(this.frames, this._seqsByOrigin, this._ranges, this._manifests, this._arriving,
      {required bool refillsStored})
      : _refillsStored = refillsStored;

  final List<PushedFrame> frames;
  final Map<OriginId, List<int>> _seqsByOrigin;
  final Map<OriginId, List<SeqRange>> _ranges;
  final List<PushedManifest> _manifests;
  final List<PushedFrame> _arriving;
  final bool _refillsStored;

  /// Envelopes the batch adds to the log: neither held nor settled, and
  /// re-pushes of lost seqs only when they fit.
  int get storedCount => _arriving.length;

  /// Manifests the batch writes: all it offered, or those of its stored
  /// frames when a range cap left frames out.
  int get manifestCount => _manifests.length;
}

/// What [GroupLog.storeManifest] did with a manifest.
enum ManifestOutcome { stored, alreadyStored, dropped }

/// A manifest the log holds, named by its declared range.
final class ManifestRef {
  const ManifestRef(this.origin, this.from, this.to, this.size);

  final OriginId origin;
  final int from;
  final int to;
  final int size;
}

final class _Member {
  _Member(this.staticHex, this.lastSeen, this.cursors, this.delivered);

  factory _Member.fromJson(Map<String, Object?> json) {
    final cursors = {for (final e in (json['cursors'] as Map<String, Object?>).entries) e.key: e.value as int};
    final delivered = json['delivered'] == null
        ? Map.of(cursors)
        : {for (final e in (json['delivered'] as Map<String, Object?>).entries) e.key: e.value as int};
    return _Member(json['static'] as String, DateTime.parse(json['last_seen'] as String), cursors, delivered);
  }

  final String staticHex;
  DateTime lastSeen;

  /// Per origin hex: highest contiguous seq the member holds.
  final Map<String, int> cursors;

  /// Per origin hex: highest seq served and acked.
  final Map<String, int> delivered;

  /// Not persisted: guards a running session against a delivery rewind.
  int generation = 0;

  Map<String, Object?> toJson() => {
        'static': staticHex,
        'last_seen': lastSeen.toIso8601String(),
        'cursors': cursors,
        'delivered': delivered,
      };
}

final class _OriginState {
  _OriginState({SeqSet? covered, SeqSet? lost})
      : covered = covered ?? SeqSet(),
        lost = lost ?? SeqSet();

  final List<int> seqs = [];
  final Map<int, _Entry> entries = {};

  /// Stored manifests, keyed by their declared range `(from, to)`.
  final Map<(int, int), _ManifestRef> manifests = {};
  final SeqSet covered;
  final SeqSet lost;

  /// Ranges of both sets, the unit the group range cap counts.
  int get rangeCount => covered.rangeCount + lost.rangeCount;

  /// A copy of the two sets only, to try a batch on before storing it.
  _OriginState copyRanges() => _OriginState(covered: covered.copy(), lost: lost.copy());

  /// Whether a push of [seq] is a duplicate: it is held, or it was delivered
  /// and compacted.
  bool isSettled(int seq) => covered.contains(seq) && !lost.contains(seq);

  void markStored(int seq) {
    covered.add(seq);
    lost.remove(seq);
  }

  /// Records that the author declared `(from, to]` in a batch that carried
  /// envelopes for [present]. The other seqs in the range are superseded
  /// cells, not missing data, so they stop counting as lost; seqs in
  /// [present] that the cap evicted again keep counting as lost. Returns
  /// whether either set changed.
  bool declare(int from, int to, Iterable<int> present) {
    if (from < 0 || to <= from || to > GroupLog.maxSeq) throw ArgumentError('invalid range ($from, $to]');
    var changed = covered.addRange(from + 1, to);
    var holeStart = from + 1;
    for (final seq in (present.where((s) => s > from && s <= to).toList()..sort())) {
      changed = lost.removeRange(holeStart, seq - 1) || changed;
      holeStart = seq + 1;
    }
    return lost.removeRange(holeStart, to) || changed;
  }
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

/// A batch would grow a seq set, or the group's sets together, past its range
/// cap.
final class RangeCapExceeded implements Exception {
  const RangeCapExceeded(this.rangeCount, this.cap);

  final int rangeCount;
  final int cap;

  @override
  String toString() => 'RangeCapExceeded($rangeCount > $cap)';
}
