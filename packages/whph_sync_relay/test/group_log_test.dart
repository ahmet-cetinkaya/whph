// ignore_for_file: implementation_imports
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/src/model/wire_bytes.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/src/seq_set.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

/// The covered and lost pairs the index of the log in [directory] holds for the origin of [originByte].
({List<Object?> covered, List<Object?> lost}) _setsOf(Directory directory, int originByte) {
  final file = File('${directory.path}/index.json');
  if (!file.existsSync()) return (covered: const [], lost: const []);
  final index = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final sets = index[List.filled(16, originByte.toRadixString(16).padLeft(2, '0')).join()] as Map<String, Object?>?;
  return (covered: sets?['covered'] as List<Object?>? ?? const [], lost: sets?['lost'] as List<Object?>? ?? const []);
}

void main() {
  late Directory tempDir;
  late RelayConfig config;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('whph-relay-grouplog-');
    config = const RelayConfig(logBytesLimit: 100 * GroupLog.diskBlockBytes, memberCountLimit: 3, cursorFlushEvery: 1);
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  Directory groupDir([String name = 'group']) => Directory('${tempDir.path}/$name');
  GroupLog openLog([RelayConfig? override, String name = 'group']) => GroupLog(groupDir(name), override ?? config);
  OriginId origin(int byte) => OriginId(Uint8List.fromList(List.filled(16, byte)));
  Uint8List frame(int size) => Uint8List.fromList(List.filled(size, 7));
  OriginId originOfIndex(int index) => OriginId(Uint8List.fromList([...List.filled(14, 0), index >> 8, index & 0xff]));
  List<PushedFrame> pushedFrames(OriginId o, List<int> seqs) =>
      [for (final seq in seqs) (origin: o, seq: seq, frame: frame(10))];

  /// Stores seqs 1..[count] of [o], declared as one contiguous range.
  void pushRun(GroupLog log, OriginId o, int count, {int size = 10}) {
    for (var seq = 1; seq <= count; seq++) {
      log.store(o, seq, frame(size));
    }
    log.declareCoverage(o, 0, count, present: [for (var seq = 1; seq <= count; seq++) seq]);
  }

  List<int> pending(GroupLog log, String member, OriginId o) => [
        for (final (origin, seq) in log.pendingFor(member))
          if (origin == o) seq,
      ];

  group('pending snapshot', () {
    test('pendingFor with a snapshot ignores seqs and origins that arrive after it', () {
      final log = openLog();
      pushRun(log, origin(1), 2);
      final snapshot = log.tops();
      pushRun(log, origin(2), 1);
      log.store(origin(1), 3, frame(10));
      log.declareCoverage(origin(1), 2, 3, present: [3]);

      expect([for (final (o, s) in log.pendingFor('a', upTo: snapshot)) (o, s)], [(origin(1), 1), (origin(1), 2)]);
      expect(log.pendingFor('a').length, 4);
    });
  });

  group('registrations', () {
    OriginRegistration registration(int originByte, int sigByte) => OriginRegistration(
          origin: origin(originByte),
          memberPub: List.filled(32, 4),
          createdHlc: Hlc.pack(1000, 1),
          sig: List.filled(64, sigByte),
        );

    test('only an exact duplicate is ignored', () {
      final log = openLog();
      expect(log.addRegistrations([registration(1, 1), registration(1, 1), registration(1, 2)]).added, 2);
      expect(log.registrations, hasLength(2));
    });

    test('rows beyond the cap are dropped and counted', () {
      final log = openLog();
      final rows = [
        for (var i = 0; i < GroupLog.maxRegistrations + 3; i++)
          OriginRegistration(
            origin: OriginId(Uint8List.fromList([...List.filled(14, 0), i >> 8, i & 255])),
            memberPub: List.filled(32, 4),
            createdHlc: Hlc.pack(1000, 1),
            sig: List.filled(64, 5),
          ),
      ];
      final result = log.addRegistrations(rows);
      expect((result.added, result.dropped), (GroupLog.maxRegistrations, 3));
    });
  });

  group('storing', () {
    test('a second write of the same seq is ignored and counted once', () {
      final log = openLog();
      expect(log.store(origin(1), 1, frame(100)), isTrue);
      expect(log.store(origin(1), 1, frame(100)), isFalse);
      log.declareCoverage(origin(1), 0, 1);
      log.checkOrPin('a', 'aa');
      expect(pending(log, 'a', origin(1)), [1], reason: 'served once');

      log.acknowledge('a', origin(1), [1]);
      log.compact();
      expect(log.readEnvelope(origin(1), 1), isNull, reason: 'one delete removes the only copy');
      expect(log.store(origin(1), 1, frame(100)), isFalse, reason: 'a compacted seq is not stored again');
    });

    test('a seq of 2^53 or more is refused', () {
      final log = openLog();
      expect(() => log.store(origin(1), 9007199254740992, frame(10)), throwsArgumentError);
      expect(log.store(origin(1), 9007199254740991, frame(10)), isTrue);
    });

    test('origins beyond the cap are refused', () {
      final log = openLog(const RelayConfig(logBytesLimit: 1 << 30));
      for (var i = 0; i < GroupLog.maxOrigins; i++) {
        log.store(originOfIndex(i), 1, frame(1));
      }
      expect(() => log.store(origin(250), 1, frame(1)), throwsA(isA<OriginCapExceeded>()));
    });
  });

  group('coverage and the relay vector', () {
    test('a declared range with a hole lets the top move past it', () {
      final log = openLog();
      for (final seq in [1, 2, 4, 5]) {
        log.store(origin(1), seq, frame(10));
      }
      log.declareCoverage(origin(1), 0, 5);
      expect(log.topOf(origin(1)), 5);
      expect(log.relayVector()[origin(1)], 5);
    });

    test('without a declaration the top stops at the first hole', () {
      final log = openLog();
      for (final seq in [1, 2, 4, 5]) {
        log.store(origin(1), seq, frame(10));
      }
      expect(log.topOf(origin(1)), 2);
    });

    test('top and floor survive compaction and a restart', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 4);
      log.acknowledge('a', origin(1), [1, 2, 3, 4]);
      log.compact();
      expect(log.readEnvelope(origin(1), 4), isNull);
      expect(log.topOf(origin(1)), 4, reason: 'compaction must not make the relay forget the origin');

      final reopened = openLog();
      expect(reopened.topOf(origin(1)), 4);
      expect(reopened.relayVector()[origin(1)], 4);
    });
  });

  group('cursors', () {
    test('a new member starts at the retained history and receives all of it', () {
      final log = openLog();
      pushRun(log, origin(1), 3);
      log.checkOrPin('late', 'cc');
      expect(pending(log, 'late', origin(1)), [1, 2, 3]);
    });

    test('an ack that leaves a gap does not move the cursor over it', () {
      final log = openLog(const RelayConfig(logBytesLimit: 2 * GroupLog.diskBlockBytes, cursorFlushEvery: 1));
      log.checkOrPin('b', 'bb');
      pushRun(log, origin(1), 6, size: 100); // the limit holds two: 1-4 are evicted
      expect(log.hasLost(origin(1), 1, 4), isTrue);

      log.acknowledge('b', origin(1), [5, 6]);
      expect(log.cursorOf('b', origin(1)), 0, reason: 'seqs 1-4 were never delivered to b');
      expect(log.gapOrigins('b'), [origin(1)]);
    });

    test('the cursor follows acks that are contiguous', () {
      final log = openLog();
      log.checkOrPin('b', 'bb');
      pushRun(log, origin(1), 4);
      log.acknowledge('b', origin(1), [1, 2]);
      expect(log.cursorOf('b', origin(1)), 2);
      log.acknowledge('b', origin(1), [3, 4]);
      expect(log.cursorOf('b', origin(1)), 4);
    });

    test('a declared hole does not stop the cursor', () {
      final log = openLog();
      log.checkOrPin('b', 'bb');
      for (final seq in [1, 3]) {
        log.store(origin(1), seq, frame(10));
      }
      log.declareCoverage(origin(1), 0, 3);
      log.acknowledge('b', origin(1), [1, 3]);
      expect(log.cursorOf('b', origin(1)), 3);
    });

    test('the cursor is persisted and survives a restart', () {
      final log = openLog();
      log.checkOrPin('b', 'bb');
      pushRun(log, origin(1), 3);
      log.acknowledge('b', origin(1), [1, 2]);
      log.flushCursors();
      expect(openLog().cursorOf('b', origin(1)), 2);
    });
  });

  group('lagging members (no silent loss)', () {
    RelayConfig tight() => const RelayConfig(logBytesLimit: 2 * GroupLog.diskBlockBytes, cursorFlushEvery: 1);

    test('under cap pressure the relay asks for no re-push of lost data', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 6, size: 100);

      expect(log.hasLost(origin(1), 1, 4), isTrue);
      expect(log.gapOrigins('slow'), [origin(1)]);
      expect(log.relayVector()[origin(1)], 6, reason: 'a re-push would be refused, so none is requested');
    });

    test('a re-push of lost data is refused while the cap is full and the gap stays visible', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 6, size: 100);

      expect(log.store(origin(1), 1, frame(100)), isFalse);
      expect(log.hasLost(origin(1), 1, 1), isTrue);
      expect(log.readEnvelope(origin(1), 5), isNotNull, reason: 'the re-push must not evict what is held');
    });

    test('three sessions at a full cap: nothing is re-served, compaction proceeds, the vector is stable', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      log.checkOrPin('author', 'aa');
      pushRun(log, origin(1), 4, size: 100);
      final vectors = <int>[];
      final served = <int>[];
      for (var session = 0; session < 3; session++) {
        vectors.add(log.relayVector()[origin(1)]!);
        final items = pending(log, 'slow', origin(1));
        served.addAll(items);
        log.acknowledge('slow', origin(1), items);
        log.acknowledge('author', origin(1), pending(log, 'author', origin(1)));
        log.compact();
        final next = 5 + session;
        log.store(origin(1), next, frame(100));
        log.declareCoverage(origin(1), next - 1, next);
      }
      expect(vectors.first, 4, reason: 'under pressure the vector is the top, not the lagging cursor');
      expect(served.toSet().length, served.length, reason: 'no seq is served twice');
      expect(log.heldSeqs(origin(1)).length, lessThan(5), reason: 'the gap member does not pin compaction');
    });

    test('a refill is delivered again to the member that lacked it', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      log.checkOrPin('gone', 'gg');
      pushRun(log, origin(1), 2);
      log.backdateLastSessionForTest(const Duration(days: 35));
      log.recordCompletedSession('a');
      log.acknowledge('a', origin(1), [1, 2]);
      log.compact();
      log.checkOrPin('gone', 'gg'); // gone returns
      expect(log.relayVector()[origin(1)], 0, reason: 'room is free, so authors are asked to re-push');

      expect(log.store(origin(1), 1, frame(10)), isTrue);
      expect(log.store(origin(1), 2, frame(10)), isTrue);
      expect(pending(log, 'gone', origin(1)), [1, 2]);
    });

    test('an ack from a session older than a refill cannot move delivery past it', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      log.checkOrPin('author', 'aa');
      pushRun(log, origin(1), 6, size: 100);
      final generation = log.generationOf('slow');
      log.acknowledge('slow', origin(1), [5, 6], generation: generation);
      log.acknowledge('author', origin(1), [5, 6]);
      log.compact(); // room is free again

      expect(log.store(origin(1), 1, frame(100)), isTrue, reason: 'refill while the session of slow still runs');
      expect(log.deliveredOf('slow', origin(1)), 0);
      log.acknowledge('slow', origin(1), [6], generation: generation);
      expect(log.deliveredOf('slow', origin(1)), 0, reason: 'a stale ack must not hide the refilled seq');
      expect(pending(log, 'slow', origin(1)), [1]);
    });

    test('a lost range is kept while a sleeping member still lacks it', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      log.checkOrPin('gone', 'gg');
      pushRun(log, origin(1), 2);
      log.backdateLastSessionForTest(const Duration(days: 35));
      log.recordCompletedSession('a');
      log.acknowledge('a', origin(1), [1, 2]);
      log.compact();
      log.compact();
      expect(log.hasLost(origin(1), 1, 2), isTrue, reason: 'gone is dormant, not forgotten');
      expect(log.gapFor('gone')[origin(1)], [(0, 2)]);
    });

    test('a lost range is pruned once every pinned member holds it', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 6, size: 100);
      log.observeClientVector('slow', origin(1), 4);
      log.compact();
      expect(log.hasLost(origin(1), 1, 4), isFalse);
      expect(log.gapFor('slow'), isEmpty);
    });

    test('a claim below the cursor is believed: the relay serves again what it has', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 4);
      log.acknowledge('a', origin(1), [1, 2, 3, 4]);
      expect(log.cursorOf('a', origin(1)), 4);

      log.observeClientVector('a', origin(1), 1); // the device reset its store
      expect(log.cursorOf('a', origin(1)), 1);
      expect(pending(log, 'a', origin(1)), [2, 3, 4]);
    });

    test('a claim below the cursor marks compacted data as lost', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 4);
      log.acknowledge('a', origin(1), [1, 2, 3, 4]);
      log.compact();
      log.observeClientVector('a', origin(1), 1);
      expect(log.gapFor('a')[origin(1)], [(1, 4)]);
    });

    test('a crash between a lost mark and the file delete is repaired at startup', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 2);
      log.flushCursors();
      final index = File('${groupDir().path}/index.json');
      index.writeAsStringSync('{"${'01' * 16}":{"covered":[[1,2]],"lost":[[1,1]]}}');

      final reopened = openLog();
      expect(reopened.hasLost(origin(1), 1, 1), isFalse, reason: 'the file is still there, so it is not lost');
      expect(reopened.readEnvelope(origin(1), 1), isNotNull);
    });

    test('eviction writes the lost marks before the files go', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 3, size: 100);
      final index = File('${groupDir().path}/index.json').readAsStringSync();
      expect(index, contains('"lost":[[1,1]]'));
    });

    test('a declared range that starts above the top does not pre-claim later seqs', () {
      final log = openLog();
      log.store(origin(1), 600, frame(10));
      // The relay-side rule lives in the session; the store itself must not
      // refuse a real seq inside a range nobody holds.
      expect(log.topOf(origin(1)), 0);
      expect(log.store(origin(1), 550, frame(10)), isTrue);
    });

    test('declaring the lost range absent resolves the lag', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 6, size: 100);
      log.declareCoverage(origin(1), 0, 4);
      expect(log.hasLost(origin(1), 1, 4), isFalse);
      expect(log.gapOrigins('slow'), isEmpty);
    });

    test('the lost range is persisted and cap pressure is recomputed at startup', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 6, size: 100);
      log.compact();
      final reopened = GroupLog(groupDir(), tight());
      expect(reopened.hasLost(origin(1), 1, 4), isTrue);
      expect(reopened.relayVector()[origin(1)], 6, reason: 'the log is still more than half full');
    });

    test('a client that holds the data by LAN moves past the lost range with its vector', () {
      final log = openLog(tight());
      log.checkOrPin('slow', 'ss');
      pushRun(log, origin(1), 6, size: 100);
      log.observeClientVector('slow', origin(1), 4);
      expect(log.cursorOf('slow', origin(1)), 4);
    });
  });

  group('retention', () {
    test('an envelope is deleted only after every active member passed it', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      log.checkOrPin('b', 'bb');
      pushRun(log, origin(1), 2);
      log.acknowledge('a', origin(1), [1, 2]);
      log.compact();
      expect(log.readEnvelope(origin(1), 1), isNotNull);

      log.acknowledge('b', origin(1), [1, 2]);
      log.compact();
      expect(log.readEnvelope(origin(1), 1), isNull);
    });

    test('a dormant member does not hold the log and its cursor is behind a lost range', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      log.checkOrPin('gone', 'gg');
      pushRun(log, origin(1), 2);
      log.backdateLastSessionForTest(const Duration(days: 35));
      log.recordCompletedSession('a'); // a is active again; gone is not
      log.acknowledge('a', origin(1), [1, 2]);
      log.compact();
      expect(log.readEnvelope(origin(1), 2), isNull);
      expect(log.hasLost(origin(1), 1, 2), isTrue, reason: 'gone must not skip this silently when it returns');
    });

    test('a completed session keeps the member active past 30 days of the pin', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 1);
      log.backdateLastSessionForTest(const Duration(days: 29));
      log.recordCompletedSession('a');
      log.backdateLastSessionForTest(const Duration(days: 0));
      expect(log.isDormant, isFalse);
      // Reopen: the refreshed last-seen was persisted.
      log.flushCursors();
      final reopened = openLog();
      expect(reopened.isDormant, isFalse);
    });

    test('pins of members unseen for the reclaim period are freed', () {
      final log = openLog();
      for (final id in ['a', 'b', 'c']) {
        log.checkOrPin(id, id * 2);
      }
      expect(() => log.checkOrPin('d', 'dd'), throwsA(isA<MemberCapExceeded>()));
      log.backdateLastSessionForTest(const Duration(days: 95));
      expect(log.checkOrPin('d', 'dd'), isTrue);
      expect(log.memberIds(), ['d']);
    });
  });

  group('manifests', () {
    OriginManifest manifest(OriginId o, int from, int to) => OriginManifest(
          origin: o,
          fromSeq: from,
          toSeq: to,
          hashes: [for (var i = from; i < to; i++) Uint8List(changeHashLength)],
          sig: Uint8List(signatureLength),
        );

    Uint8List bytes(OriginManifest m) {
      final w = ByteWriter();
      m.writeTo(w);
      return w.take();
    }

    test('are stored once per declared range and not double counted', () {
      final log = openLog();
      pushRun(log, origin(1), 3);
      final wide = bytes(manifest(origin(1), 0, 3));
      expect(log.storeManifest(origin(1), 0, 3, wide), ManifestOutcome.stored);
      expect(log.storeManifest(origin(1), 0, 3, wide), ManifestOutcome.alreadyStored);
      expect(log.storeManifest(origin(1), 0, 2, bytes(manifest(origin(1), 0, 2))), ManifestOutcome.stored,
          reason: 'a narrower range with the same start is a different key');
      expect(log.manifestsCovering(origin(1), 3).map((m) => (m.from, m.to)), [(0, 3)]);
      expect(log.manifestsCovering(origin(1), 2).length, 2);
    });

    test('are removed once no covered envelope is kept', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 2);
      log.storeManifest(origin(1), 0, 2, bytes(manifest(origin(1), 0, 2)));
      log.acknowledge('a', origin(1), [1, 2]);
      log.compact();
      expect(log.manifestsCovering(origin(1), 1), isEmpty);
    });

    test('count toward the byte cap', () {
      final log = openLog(const RelayConfig(logBytesLimit: 3 * GroupLog.diskBlockBytes));
      pushRun(log, origin(1), 2, size: 50);
      log.storeManifest(origin(1), 0, 2, bytes(manifest(origin(1), 0, 2)));
      log.storeManifest(origin(1), 0, 1, bytes(manifest(origin(1), 0, 1)));
      expect(log.readEnvelope(origin(1), 1), isNull, reason: 'manifest bytes forced eviction');
    });

    test('an origin holds at most its manifest cap and the next one is dropped', () {
      final log = openLog(const RelayConfig(maxManifestsPerOrigin: 3));
      final author = origin(1);
      ManifestOutcome storeSingle(int seq) =>
          log.storeManifest(author, seq - 1, seq, bytes(manifest(author, seq - 1, seq)));

      expect([for (var seq = 1; seq <= 4; seq++) storeSingle(seq)],
          [ManifestOutcome.stored, ManifestOutcome.stored, ManifestOutcome.stored, ManifestOutcome.dropped]);
      expect(log.manifestsCovering(author, 4), isEmpty);
      expect(log.storeManifest(origin(2), 0, 1, bytes(manifest(origin(2), 0, 1))), ManifestOutcome.stored,
          reason: 'the cap is per origin');
    });

    test('an origin at its manifest cap still stores the only cover of a held envelope', () {
      final log = openLog(const RelayConfig(maxManifestsPerOrigin: 2));
      final author = origin(1);
      pushRun(log, author, 3);
      ManifestOutcome storeRange(int from, int to) =>
          log.storeManifest(author, from, to, bytes(manifest(author, from, to)));

      expect([storeRange(0, 1), storeRange(1, 2)], everyElement(ManifestOutcome.stored));
      expect(storeRange(0, 2), ManifestOutcome.dropped, reason: 'seqs 1 and 2 already have a cover');
      expect(storeRange(2, 3), ManifestOutcome.stored, reason: 'without it receivers refuse seq 3');
      expect(log.manifestsCovering(author, 3), hasLength(1));
    });

    test('a manifest range that no message can carry is refused', () {
      final log = openLog();
      expect(() => log.storeManifest(origin(1), 0, 1001, bytes(manifest(origin(1), 0, 1))), throwsArgumentError);
      expect(() => log.storeManifest(origin(1), 3, 3, bytes(manifest(origin(1), 0, 1))), throwsArgumentError);
    });

    test('a fifth manifest covering one seq is dropped, and ranges that only touch do not count', () {
      final log = openLog();
      final author = origin(1);
      ManifestOutcome storeRange(int from, int to) =>
          log.storeManifest(author, from, to, bytes(manifest(author, from, to)));

      // Each of these covers seq 3.
      expect([storeRange(0, 3), storeRange(1, 3), storeRange(2, 3), storeRange(2, 4)],
          everyElement(ManifestOutcome.stored));
      expect(storeRange(0, 5), ManifestOutcome.dropped);
      expect(storeRange(3, 5), ManifestOutcome.stored, reason: '(3, 5] starts after seq 3, so seq 4 has two');
      expect(log.manifestsCovering(author, 3), hasLength(4));
    });

    test('two manifests that meet at one seq each cover only their own side of it', () {
      final log = openLog(const RelayConfig(maxManifestsCoveringSeq: 2));
      final author = origin(1);
      ManifestOutcome storeRange(int from, int to) =>
          log.storeManifest(author, from, to, bytes(manifest(author, from, to)));

      expect([storeRange(0, 2), storeRange(2, 4)], everyElement(ManifestOutcome.stored));
      expect(storeRange(0, 4), ManifestOutcome.stored, reason: 'no seq of (0, 4] is covered twice yet');
    });

    test('a frame the range cap leaves out is not declared held, so its author sends it again', () {
      final log = openLog(const RelayConfig(maxRangesPerSeqSet: 2));
      final author = origin(1);
      log.storeBatch(log.planBatch(pushedFrames(author, [1, 3]), {
        author: [SeqRange(0, 1), SeqRange(2, 3)]
      }));

      log.storeBatch(log.planBatch(pushedFrames(author, [2, 4, 6, 8]), {
        author: [SeqRange(1, 2), SeqRange(3, 4), SeqRange(5, 6), SeqRange(7, 8)]
      }));

      expect(log.heldSeqs(author), [1, 2, 3]);
      expect(log.topOf(author), 3, reason: 'seq 4 was not stored');
      expect(log.store(author, 4, frame(10)), isTrue);
    });

    test('a re-push that fits only without its manifest is planned as refused', () {
      final log = openLog(const RelayConfig(logBytesLimit: 3 * GroupLog.diskBlockBytes));
      final author = origin(1);
      for (var seq = 1; seq <= 3; seq++) {
        log.store(author, seq, frame(10));
      }
      log.discardUnservable(author, 2);

      final plan = log.planBatch(pushedFrames(author, [2]), {
        author: [SeqRange(1, 2)]
      }, manifests: [
        (origin: author, from: 1, to: 2, bytes: bytes(manifest(author, 1, 2)))
      ]);
      log.storeBatch(plan);

      expect(plan.storedCount, log.heldSeqs(author).contains(2) ? 1 : 0, reason: 'all stored or all refused');
    });

    test('a re-push the full log refuses stops the relay asking for it', () {
      final log = openLog(const RelayConfig(logBytesLimit: 4 * GroupLog.diskBlockBytes));
      final author = origin(1);
      log.checkOrPin('member', 'aa');
      log.store(author, 1, frame(10));
      log.discardUnservable(author, 1);
      for (var seq = 1; seq <= 4; seq++) {
        log.store(origin(2), seq, frame(10));
      }
      expect(log.relayVector()[author], 0, reason: 'the lost seq is asked for');

      log.planBatch(pushedFrames(author, [1]), const {});

      expect(log.relayVector()[author], 1);
    });

    test('a manifest of an envelope already delivered does not pass the manifest cap', () {
      final log = openLog(const RelayConfig(maxManifestsPerOrigin: 1));
      final author = origin(1);
      log.storeManifest(author, 0, 1, bytes(manifest(author, 0, 1)));
      log.declareCoverage(author, 0, 5);

      final dropped = log.storeBatch(log.planBatch(pushedFrames(author, [2]), const {},
          manifests: [(origin: author, from: 1, to: 2, bytes: bytes(manifest(author, 1, 2)))]));

      expect(dropped, 1);
    });

    test('a manifest over the cover cap is kept when a held envelope has no other cover', () {
      final log = openLog(const RelayConfig(maxManifestsCoveringSeq: 2));
      final author = origin(1);
      pushRun(log, author, 3);
      ManifestOutcome storeRange(int from, int to) =>
          log.storeManifest(author, from, to, bytes(manifest(author, from, to)));
      expect([storeRange(0, 1), storeRange(0, 2)], everyElement(ManifestOutcome.stored));

      expect(storeRange(0, 3), ManifestOutcome.stored, reason: 'without it receivers refuse seq 3');
    });

    test('the manifest caps default to 4 096 per session and per origin, and 4 per seq', () {
      const defaults = RelayConfig();
      expect((defaults.maxIngestManifestsPerSession, defaults.maxManifestsPerOrigin, defaults.maxManifestsCoveringSeq),
          (4096, 4096, 4));
    });
  });

  group('sessions and files', () {
    test('a completed session writes meta.json and a sweep marks the group dormant at 30 days', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      log.recordCompletedSession('a');
      expect(File('${groupDir().path}/meta.json').readAsStringSync(), contains('last_completed_session'));

      log.backdateLastSessionForTest(const Duration(days: 35));
      expect(log.isDormantNoted, isFalse);
      log.sweep();
      expect(log.isDormantNoted, isTrue);
      expect(openLog().isDormantNoted, isTrue, reason: 'persisted in meta.json');
    });

    test('a sweep with no change writes no members file', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 2);
      log.acknowledge('a', origin(1), [1, 2]);
      log.sweep();
      final members = File('${groupDir().path}/members.json')..deleteSync();

      log.sweep();

      expect(members.existsSync(), isFalse);
    });

    test('a member write that failed is retried by the next flush', () {
      final log = openLog();
      final blocker = Directory('${groupDir().path}/members.json.tmp')..createSync();
      expect(() => log.checkOrPin('a', 'aa'), throwsA(isA<FileSystemException>()));
      blocker.deleteSync();

      log.flushCursors();

      expect(openLog().memberIds(), ['a']);
    });

    test('a completed session writes the member file', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      final members = File('${groupDir().path}/members.json')..deleteSync();

      log.recordCompletedSession('a');

      expect(members.existsSync(), isTrue);
    });

    test('an ack the flush interval has not written yet is written by the next sweep', () {
      final log = openLog(const RelayConfig(cursorFlushEvery: 100));
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 2);
      log.acknowledge('a', origin(1), [1, 2]);

      log.sweep();

      expect(openLog().cursorOf('a', origin(1)), 2);
    });

    test('a group that never completed a session is reclaimed once its creation is past the reclaim age', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 2);
      log.backdateCreationForTest(const Duration(days: 95));

      final reopened = openLog()..sweep();

      expect(reopened.memberIds(), isEmpty, reason: 'the stale pin was collected');
      expect(reopened.readEnvelope(origin(1), 1), isNull);
      expect(reopened.relayVector(), isEmpty);
    });

    test('a group loaded without a creation time gains one and is not reclaimed at once', () {
      final log = openLog();
      pushRun(log, origin(1), 2);
      final meta = File('${groupDir().path}/meta.json')
        ..writeAsStringSync(jsonEncode({'last_completed_session': null, 'dormant_noted': false}));

      final reopened = openLog()..sweep();

      expect(jsonDecode(meta.readAsStringSync()), contains('created_at'));
      expect(reopened.readEnvelope(origin(1), 1), isNotNull);
    });

    test('a group is reclaimed after 90 days idle and answers empty', () {
      final log = openLog();
      log.checkOrPin('a', 'aa');
      pushRun(log, origin(1), 2);
      log.backdateLastSessionForTest(const Duration(days: 95));
      log.sweep();
      expect(log.readEnvelope(origin(1), 1), isNull);
      expect(log.relayVector(), isEmpty);
    });

    test('pins persist across a restart and refuse a different static key', () {
      final log = openLog();
      expect(log.checkOrPin('A', 'aa'), isTrue);
      expect(log.checkOrPin('A', 'bb'), isFalse);
      final reopened = openLog();
      expect(reopened.checkOrPin('A', 'bb'), isFalse);
      expect(reopened.checkOrPin('A', 'aa'), isTrue);
    });

    test('startup scan rebuilds the index and removes leftover temporary files', () {
      final log = openLog();
      pushRun(log, origin(1), 3);
      final originDir = Directory(groupDir().listSync().whereType<Directory>().single.listSync().single.path);
      File('${originDir.path}/00000000000000000009.env.tmp').writeAsBytesSync([1]);

      final reopened = openLog();
      expect(reopened.readEnvelope(origin(1), 2), isNotNull);
      expect(reopened.topOf(origin(1)), 3);
      expect(originDir.listSync().whereType<File>().where((f) => f.path.endsWith('.tmp')), isEmpty);
    });

    test('member ids are validated and bounded', () {
      expect(GroupLog.isValidMemberId(''), isFalse);
      expect(GroupLog.isValidMemberId('a\nb'), isFalse);
      expect(GroupLog.isValidMemberId('x' * (GroupLog.maxMemberIdBytes + 1)), isFalse);
      expect(GroupLog.isValidMemberId('valid-member'), isTrue);
    });
  });

  group('SeqSet', () {
    test('merges adjacent ranges and reports the run from 1', () {
      final set = SeqSet()
        ..addRange(1, 3)
        ..addRange(5, 6);
      expect(set.contiguousFromOne, 3);
      set.add(4);
      expect(set.contiguousFromOne, 6);
      expect(set.toJson(), [
        [1, 6]
      ]);
    });

    test('removing from the middle splits a range', () {
      final set = SeqSet()..addRange(1, 10);
      set.removeRange(4, 6);
      expect(set.toJson(), [
        [1, 3],
        [7, 10]
      ]);
      expect(set.intersects(4, 6), isFalse);
      expect(set.intersects(6, 7), isTrue);
    });

    test('round trips through JSON', () {
      final set = SeqSet()
        ..addRange(2, 4)
        ..addRange(9, 9);
      expect(SeqSet.fromJson(set.toJson()).toJson(), set.toJson());
    });

    test('reads null as empty and refuses ranges that toJson never writes', () {
      expect(SeqSet.fromJson(null).isEmpty, isTrue);
      final malformed = {
        'not a list': {'a': 1},
        'not a pair': [
          [1, 2, 3]
        ],
        'reversed': [
          [4, 2]
        ],
        'seq 0': [
          [0, 2]
        ],
        'after the largest int': [
          [1, 9223372036854775807],
          [5, 6]
        ],
      };
      for (final MapEntry(key: name, value: json) in malformed.entries) {
        expect(() => SeqSet.fromJson(json), throwsFormatException, reason: name);
      }
    });

    test('reports whether a change changed the set', () {
      final set = SeqSet()..addRange(1, 5);
      expect(set.addRange(2, 3), isFalse);
      expect(set.removeRange(7, 9), isFalse);
      expect(set.addRange(6, 6), isTrue);
      expect(set.removeRange(1, 1), isTrue);
    });

    test('finds the highest seq below a bound and adds the part of another set inside a range', () {
      final set = SeqSet()
        ..addRange(2, 4)
        ..addRange(8, 9);
      expect([2, 4, 7, 20].map(set.highestBelow), [0, 3, 4, 9]);
      expect((SeqSet()..addOverlap(set, 3, 8)).toJson(), [
        [3, 4],
        [8, 8]
      ]);
    });
  });

  group('range caps', () {
    String originKey(int byte) => byte.toRadixString(16).padLeft(2, '0') * 16;

    Map<String, Object?> indexOnDisk(Directory dir) =>
        jsonDecode(File('${dir.path}/index.json').readAsStringSync()) as Map<String, Object?>;

    void writeIndex(Directory dir, List<List<int>> covered) {
      dir.createSync(recursive: true);
      File('${dir.path}/index.json').writeAsStringSync(jsonEncode({
        originKey(1): {'covered': covered, 'lost': []}
      }));
    }

    test('evictions under declared holes keep lost at one range, and the index reloads', () {
      const evictions = 2000;
      const size = 10;
      const limited = RelayConfig(logBytesLimit: evictions * GroupLog.diskBlockBytes);
      final log = openLog(limited);
      final author = origin(1);
      // The author holds the even seqs; the odd ones are superseded cells it declared.
      final evens = [for (var seq = 2; seq <= 2 * evictions; seq += 2) seq];
      for (final seq in evens) {
        log.store(author, seq, frame(size));
      }
      log.declareCoverage(author, 0, 2 * evictions, present: evens);

      // One envelope of another origin as large as the log evicts all of the author's.
      log.store(origin(2), 1, frame(evictions * GroupLog.diskBlockBytes));

      expect(log.heldSeqs(author), isEmpty);
      final lost = (indexOnDisk(groupDir())[originKey(1)] as Map<String, Object?>)['lost'] as List<Object?>;
      expect(lost.length, lessThanOrEqualTo(2));
      expect(openLog(limited).hasLost(author, 2, 2 * evictions), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2))); // 2 000 synced writes

    test('a batch of re-pushes the full log refuses is tried as refused, so it cannot split lost past the cap', () {
      const seqs = 20;
      final log = openLog(const RelayConfig(logBytesLimit: seqs * GroupLog.diskBlockBytes, maxRangesPerSeqSet: 4));
      final author = origin(1);
      log.storeBatch(log.planBatch(pushedFrames(author, [for (var seq = 1; seq <= seqs; seq++) seq]), {
        author: [SeqRange(0, seqs)]
      }));
      log.store(origin(2), 1, frame(seqs * GroupLog.diskBlockBytes));
      expect(log.hasLost(author, 1, seqs), isTrue, reason: 'the full log evicted every envelope of the author');

      // Kept lost, seqs 2, 4, ..., 12 would each stand alone once the declared
      // holes between them are no longer lost: six ranges.
      expect(
          () => log.planBatch(pushedFrames(author, [2, 4, 6, 8, 10, 12]), {
                author: [SeqRange(0, 12)]
              }),
          throwsA(isA<RangeCapExceeded>()));

      final contiguous = log.planBatch(pushedFrames(author, [1, 2, 3, 4, 5, 6]), {
        author: [SeqRange(0, 6)]
      });
      expect(contiguous.storedCount, 0, reason: 'the full log has no room for a re-push');
      log.storeBatch(contiguous);
      expect(log.hasLost(author, 1, seqs), isTrue);
    });

    bool inPairs(List<Object?> pairs, int seq) =>
        pairs.cast<List<Object?>>().any((pair) => seq >= (pair[0]! as int) && seq <= (pair[1]! as int));

    test('a capped batch whose vector fell below the top declares nothing it leaves out', () {
      final log = openLog(const RelayConfig(maxRangesPerSeqSet: 3));
      final author = origin(1);
      log.checkOrPin('member', 'aa');
      pushRun(log, author, 10);
      log.discardUnservable(author, 5);

      final run = [for (var seq = 11; seq <= 20; seq++) seq];
      log.storeBatch(log.planBatch(pushedFrames(author, [...run, 30, 40, 50]), {
        author: [SeqRange(10, 20), SeqRange(29, 30), SeqRange(39, 40), SeqRange(49, 50)]
      }));

      expect(log.relayVector()[author], 4);
      expect(log.topOf(author), 10, reason: '11 to 20 were not stored');
      expect(run.where((seq) => !log.store(author, seq, frame(10))), isEmpty);
    });

    test('after a capped batch every pushed seq is held, lost, settled before or not counted as received', () {
      final random = Random(343);
      final author = origin(1);
      for (var round = 0; round < 40; round++) {
        final name = 'rule$round';
        final log = openLog(const RelayConfig(maxRangesPerSeqSet: 3), name);
        log.checkOrPin('member', 'aa');
        for (var step = 0; step < 6; step++) {
          if (random.nextBool() && log.heldSeqs(author).isNotEmpty) {
            log.discardUnservable(author, log.heldSeqs(author)[random.nextInt(log.heldSeqs(author).length)]);
          }
          final start = random.nextInt(log.topOf(author) + 3);
          final end = start + 1 + random.nextInt(5);
          final far = {for (var i = random.nextInt(4); i > 0; i--) end + 2 + random.nextInt(20)}.toList()..sort();
          // Some seqs of the run are superseded cells the author declares without sending.
          final run = [
            for (var seq = start + 1; seq <= end; seq++)
              if (seq == end || random.nextInt(4) > 0) seq
          ];
          final pushed = [...run, ...far];
          log.persistIndex();
          final before = _setsOf(groupDir(name), 1);
          try {
            log.storeBatch(log.planBatch(pushedFrames(author, pushed), {
              author: [SeqRange(start, end), for (final seq in far) SeqRange(seq - 1, seq)]
            }));
          } on RangeCapExceeded {
            continue;
          }
          log.persistIndex();
          final after = _setsOf(groupDir(name), 1);
          for (final seq in pushed) {
            final settledBefore = inPairs(before.covered, seq) && !inPairs(before.lost, seq);
            expect(
                log.heldSeqs(author).contains(seq) ||
                    inPairs(after.lost, seq) ||
                    settledBefore ||
                    !inPairs(after.covered, seq),
                isTrue,
                reason: 'round $round step $step: seq $seq of $pushed counts as received and is not there');
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a batch that evicts its own envelopes leaves their declared run as one lost range', () {
      const size = 10;
      final log = openLog(const RelayConfig(logBytesLimit: 20 * GroupLog.diskBlockBytes, maxRangesPerSeqSet: 4));
      final author = origin(1);
      // High seqs fill the log; nothing declares the seqs below them.
      for (var seq = 1000; seq < 1020; seq++) {
        log.store(author, seq, frame(size));
      }

      final evens = [2, 4, 6, 8, 10, 12];
      log.storeBatch(log.planBatch(pushedFrames(author, evens), {
        author: [SeqRange(0, 12)]
      }));

      expect(log.heldSeqs(author), isNot(contains(anyOf(evens))), reason: 'the lowest seqs are evicted first');
      final lost = (indexOnDisk(groupDir())[originKey(1)] as Map<String, Object?>)['lost'] as List<Object?>;
      expect(lost, [
        [1, 12]
      ]);
    });

    test('an envelope evicted by a batch that declared it superseded is not lost', () {
      final log = openLog(const RelayConfig(logBytesLimit: 3 * GroupLog.diskBlockBytes));
      final author = origin(1);
      log.storeBatch(log.planBatch(pushedFrames(author, [1, 2, 3]), {
        author: [SeqRange(0, 3)]
      }));

      log.storeBatch(log.planBatch(pushedFrames(author, [4]), {
        author: [SeqRange(0, 4)]
      }));

      expect(log.heldSeqs(author), [2, 3, 4]);
      expect(log.hasLost(author, 1, 4), isFalse);
    });

    test('a batch with an origin past the origin cap is refused before anything is written', () {
      final log = openLog();
      final frames = [
        for (var i = 0; i <= GroupLog.maxOrigins; i++) (origin: originOfIndex(i), seq: 1, frame: frame(1)),
      ];

      expect(() => log.planBatch(frames, const {}), throwsA(isA<OriginCapExceeded>()));
      expect(log.relayVector(), isEmpty);
    });

    test('an eviction marks no seq lost that the author never declared, so a later push of it is stored', () {
      const size = 10;
      final log = openLog(const RelayConfig(logBytesLimit: 2 * GroupLog.diskBlockBytes));
      final author = origin(1);
      final other = origin(2);
      // Seq 10 arrives before 1-9, so nothing declares 1-9.
      log.store(author, 10, frame(size));
      log.store(other, 1, frame(size));
      log.store(other, 2, frame(size));

      expect(log.hasLost(author, 10, 10), isTrue, reason: 'the full log evicted the oldest envelope');
      expect(log.hasLost(author, 1, 9), isFalse);
      expect(log.store(author, 5, frame(size)), isTrue, reason: 'a lost seq would be refused while the log is full');
    });

    test('an index whose ranges are unordered, overlapping or adjacent is unreadable', () {
      final malformed = {
        'unordered': [
          [5, 6],
          [1, 2]
        ],
        'overlapping': [
          [1, 4],
          [3, 6]
        ],
        'adjacent': [
          [1, 2],
          [3, 4]
        ],
      };
      for (final MapEntry(key: name, value: covered) in malformed.entries) {
        writeIndex(groupDir(name), covered);
        expect(() => openLog(config, name), throwsStateError, reason: name);
      }
    });

    test('an index over a range cap loads and reports it', () {
      writeIndex(groupDir(), [
        [1, 1],
        [3, 3],
        [5, 5]
      ]);

      final log = openLog(const RelayConfig(maxRangesPerSeqSet: 2));

      expect(log.isOverRangeCap, isTrue);
      expect(log.topOf(origin(1)), 1);
    });

    test('a batch whose envelopes are all duplicates writes no index', () {
      final log = openLog();
      final author = origin(1);
      void storeBatch() {
        log.storeBatch(log.planBatch(pushedFrames(author, [1, 2, 3]), {
          author: [SeqRange(0, 3)]
        }));
        log.persistIndex();
      }

      storeBatch();
      final index = File('${groupDir().path}/index.json')..deleteSync();
      storeBatch();

      expect(index.existsSync(), isFalse);
    });
  });

  group('disk cost', () {
    const block = GroupLog.diskBlockBytes;
    const roomy = RelayConfig(logBytesLimit: 1 << 30, maxManifestsPerOrigin: 10000, maxManifestsCoveringSeq: 10000);

    test('a file counts as whole 4 KiB blocks, at least one', () {
      expect([0, 1, block, block + 1, 5000].map(GroupLog.diskCost), [block, block, block, 2 * block, 2 * block]);
    });

    test('the default log limit is 1 GiB', () {
      expect(const RelayConfig().logBytesLimit, 1 << 30);
    });

    test('a 5 000-byte envelope counts as 8 192 bytes, also after a restart', () {
      final log = openLog(roomy);
      log.store(origin(1), 1, frame(5000));

      expect(log.chargedBytes, 8192);
      expect(openLog(roomy).chargedBytes, 8192);
    });

    test('10 000 manifests of 100 bytes count as 40 960 000 bytes, also after a restart', () {
      final log = openLog(roomy);
      for (var from = 0; from < 10000; from++) {
        expect(log.storeManifest(origin(1), from, from + 1, frame(100)), ManifestOutcome.stored);
      }

      expect(log.chargedBytes, 40960000);
      expect(openLog(roomy).chargedBytes, 40960000);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('a pruned manifest gives back its whole disk cost', () {
      final log = openLog(const RelayConfig(logBytesLimit: 2 * block));
      log.store(origin(1), 1, frame(10));
      log.storeManifest(origin(1), 0, 1, frame(100));
      log.store(origin(2), 1, frame(10)); // evicts the envelope of origin 1; its manifest now covers nothing

      log.store(origin(2), 2, frame(10)); // pruning that manifest makes the room

      expect(log.heldSeqs(origin(2)), [1, 2]);
      expect(log.chargedBytes, 2 * block);
    });

    test('a re-push of a lost seq that fits by length but not by disk cost is refused', () {
      final log = openLog(const RelayConfig(logBytesLimit: 2 * block + 1000));
      pushRun(log, origin(1), 3, size: 100); // two envelopes fit: seq 1 is evicted
      expect(log.hasLost(origin(1), 1, 1), isTrue);

      final plan = log.planBatch(pushedFrames(origin(1), [1]), const {});
      log.storeBatch(plan);

      expect(plan.storedCount, 0, reason: 'the batch trial refuses the refill');
      expect(log.store(origin(1), 1, frame(10)), isFalse, reason: 'a single store refuses it too');
      expect(log.heldSeqs(origin(1)), [2, 3]);
    });
  });
}
