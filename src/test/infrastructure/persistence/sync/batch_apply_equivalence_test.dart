// Batch-apply equivalence oracle test: compares reference per-cell store
// (B1) versus production store (B2) across at least 1,000 generated batches
// mixing all required edge cases, exact HLCs, full session stats, held-for-key,
// write failures, duplicates, deletes, and parent/child task rows.
@Tags(['sim-drift'])
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_change_store.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_table_policy.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import '../../shared/features/sync/drift_session_test_support.dart';
import '../../shared/features/sync/sync_security_test_support.dart';
import 'drift_sync_test_support.dart';

int _envInt(String name, int fallback) => int.tryParse(Platform.environment[name] ?? '') ?? fallback;

const String _failingContent = 'boom';
const List<int> _scanWindowSizes = [2, 256];
const int _scanWalkSteps = 4;

/// The reference path of today's per-cell commit: every item through
/// `applyRemote` and every held removal through `removeHeld`. The production
/// store is the stock one with the batched methods.
class ReferenceSyncStore extends DriftAsyncSyncStore {
  ReferenceSyncStore(super.store);

  @override
  Future<List<ApplyOutcome>> applyRemoteBatch(List<RemoteItem> items, {required int nowMs}) async => [
        for (final item in items) await applyRemote(item.change, item.manifest, nowMs: nowMs),
      ];

  @override
  Future<void> removeHeldAll(List<(String, int)> positions) async {
    for (final (origin, seq) in positions) {
      await removeHeld(origin, seq);
    }
  }
}

class _EquivalenceRun {
  final int seed;
  final int batchCount;
  final Directory scratch;
  late final Random random;

  late SecurityDevice securityA;
  late SecurityDevice securityB1;
  late SecurityDevice securityB2;

  late DriftEngineDevice engineA;
  late DriftEngineDevice engineB1;
  late DriftEngineDevice engineB2;

  int _mockTime = 1700000000000;

  _EquivalenceRun(this.seed, this.batchCount, this.scratch) {
    random = Random(seed);
  }

  Future<void> open() async {
    securityA = await SecurityDevice.open('sender', scratch);
    securityB1 = await SecurityDevice.open('receiverB1', scratch);
    securityB2 = await SecurityDevice.open('receiverB2', scratch);

    engineA = DriftEngineDevice.over(securityA, nowMs: () => _mockTime);
    engineB1 = DriftEngineDevice.over(securityB1,
        nowMs: () => _mockTime, store: ReferenceSyncStore(securityB1.database.store));
    engineB2 = DriftEngineDevice.over(securityB2,
        nowMs: () => _mockTime, store: DriftAsyncSyncStore(securityB2.database.store));

    await pairDevices(securityA, securityB1);
    await pairDevices(securityA, securityB2);

    // Initial full sync to establish identical baseline state
    await _syncPair(engineA, engineB1);
    await _syncPair(engineA, engineB2);

    // Install write failure trigger on B1 and B2 for fail-note-id-%
    for (final db in [securityB1.database.db, securityB2.database.db]) {
      await db.customStatement('''
        CREATE TRIGGER fail_target_content_trigger
        BEFORE INSERT ON note_table
        FOR EACH ROW
        WHEN NEW.content = '$_failingContent'
        BEGIN
          SELECT RAISE(ABORT, 'forced write failure for content');
        END;
      ''');
      await db.customStatement('''
        CREATE TRIGGER fail_target_note_trigger
        BEFORE INSERT ON note_table
        FOR EACH ROW
        WHEN NEW.id LIKE 'fail-note-id-%'
        BEGIN
          SELECT RAISE(ABORT, 'forced write failure for fail-note-id');
        END;
      ''');
    }
  }

  Future<void> close() async {
    await engineA.close();
    await engineB1.close();
    await engineB2.close();
  }

  Future<void> runBatches() async {
    for (var batchIdx = 0; batchIdx < batchCount; batchIdx++) {
      _mockTime += 1000;
      await _performRandomOps(batchIdx);

      // Run session A -> B1 then A -> B2 sequentially
      final res1 = await _runSession(engineA, engineB1);
      final res2 = await _runSession(engineA, engineB2);

      expect(res1.exchanged, isTrue, reason: 'seed $seed batch $batchIdx B1 session failed: $res1');
      expect(res2.exchanged, isTrue, reason: 'seed $seed batch $batchIdx B2 session failed: $res2');

      // Compare session stats exactly
      _compareStats(batchIdx, res1.stats, res2.stats);

      // Compare database states of B1 and B2
      await _compareReceivers(batchIdx);
      await _expectWindowsMatchNextOfOrigin(batchIdx);
    }
  }

  /// The send scan reads a window instead of one entry per position; for the
  /// state this batch left on the receiver, both must show the same entries.
  Future<void> _expectWindowsMatchNextOfOrigin(int batchIdx) async {
    final store = DriftAsyncSyncStore(securityB2.database.store);
    final origin = securityA.database.origin;
    for (final windowSize in _scanWindowSizes) {
      var position = 0;
      for (var step = 0; step < _scanWalkSteps; step++) {
        final window = await store.scanWindow(origin, position, windowSize);
        final fromWindow = window.entryAfter(position)!;
        final direct = await store.nextOfOrigin(origin, position);
        expect(_describeEntry(fromWindow), _describeEntry(direct),
            reason: 'seed $seed batch $batchIdx window $windowSize after $position');
        final next = [fromWindow.cell?.record.originSeq, fromWindow.held?.seq, fromWindow.superseded?.$1]
            .whereType<int>()
            .fold<int?>(null, (lowest, seq) => lowest == null || seq < lowest ? seq : lowest);
        if (next == null) break;
        // The same window answers for the next position unless it ran out.
        final reused = window.entryAfter(next);
        if (reused != null) {
          expect(_describeEntry(reused), _describeEntry(await store.nextOfOrigin(origin, next)),
              reason: 'seed $seed batch $batchIdx reused window $windowSize after $next');
        }
        position = next;
      }
    }
  }

  String _describeEntry(OriginScanEntry entry) {
    final cell = entry.cell;
    final held = entry.held;
    return '${cell == null ? null : '${cell.record.originSeq}/${cell.record.key}/${cell.record.clock}/${cell.manifest != null}'} '
        '${held?.seq} ${entry.superseded}';
  }

  Future<bool> _syncPair(DriftEngineDevice sender, DriftEngineDevice receiver) async {
    final result = await _runSession(sender, receiver);
    return result.exchanged;
  }

  Future<SessionResult> _runSession(DriftEngineDevice sender, DriftEngineDevice receiver) async {
    final (initEnd, respEnd) = InMemoryTransport.pair();
    final results = await Future.wait([
      sender.initiate(initEnd, receiver.security.membership.memberId),
      receiver.respond(respEnd),
    ]);
    return results.last;
  }

  void _compareStats(int batchIdx, SessionStats s1, SessionStats s2) {
    expect(s1.applied, s2.applied, reason: 'seed $seed batch $batchIdx applied stat differs');
    expect(s1.unchanged, s2.unchanged, reason: 'seed $seed batch $batchIdx unchanged stat differs');
    expect(s1.failed, s2.failed, reason: 'seed $seed batch $batchIdx failed stat differs');
    expect(s1.heldMissingKey, s2.heldMissingKey, reason: 'seed $seed batch $batchIdx heldMissingKey stat differs');
    expect(s1.heldUnverified, s2.heldUnverified, reason: 'seed $seed batch $batchIdx heldUnverified stat differs');
    expect(s1.batchesApplied, s2.batchesApplied, reason: 'seed $seed batch $batchIdx batchesApplied stat differs');
    expect(s1.envelopesReceived, s2.envelopesReceived,
        reason: 'seed $seed batch $batchIdx envelopesReceived stat differs');
  }

  Future<void> _performRandomOps(int batchIdx) async {
    final hlcVal = (_mockTime + batchIdx) << hlcBits;
    await securityA.database.sql('UPDATE sync_state SET hlc = ?', [hlcVal]);

    final devA = securityA.database;
    final r = random.nextDouble();

    if (batchIdx % 10 == 0) {
      final failId = 'fail-note-id-$batchIdx';
      await devA.insertNote(failId, 'fail-title-$batchIdx');
      await devA.setTitle(failId, 'updated-fail-$batchIdx');
    } else if (batchIdx % 7 == 3) {
      // A cell that fails while it is the first to create its row, then a
      // later cell of the same row: nothing the failed cell created may be
      // reused by the later one.
      final rowId = 'n_rollback_$batchIdx';
      await devA.sql(
          "INSERT INTO note_table (id, created_date, title, content) VALUES ('$rowId', 1, 'kept-$batchIdx', '$_failingContent')");
    } else if (batchIdx % 15 == 0) {
      await devA.sql(
          "INSERT INTO note_table (id, created_date, title, content) VALUES ('n_unknown_$batchIdx', 1, 'unknown', 'body')");
    } else if (r < 0.3) {
      final noteId = 'n_${batchIdx}_${random.nextInt(5)}';
      await devA.insertNote(noteId, 'title-$batchIdx');
      if (random.nextBool()) {
        await devA.setTitle(noteId, 'title-updated-$batchIdx');
      }
      if (random.nextDouble() < 0.2) {
        await devA.sql('UPDATE note_table SET deleted_date = ? WHERE id = ?', [1000 + batchIdx, noteId]);
      }
    } else if (r < 0.6) {
      final taskId = 't_${batchIdx}_${random.nextInt(5)}';
      await devA.sql(
          "INSERT INTO task_table (id, created_date, title, parent_task_id) VALUES ('$taskId', 1, 'task-$batchIdx', NULL)");
      if (random.nextDouble() < 0.3) {
        final childId = 'child_${batchIdx}_${random.nextInt(5)}';
        await devA.sql(
            "INSERT INTO task_table (id, created_date, title, parent_task_id) VALUES ('$childId', 1, 'child-$batchIdx', '$taskId')");
      }
    } else {
      final noteId = 'n_static_$batchIdx';
      await devA.insertNote(noteId, 'static-title');
      await devA.setTitle(noteId, 'static-title');
    }
  }

  Future<void> _compareReceivers(int batchIdx) async {
    final contentB1 = await securityB1.database.content();
    final contentB2 = await securityB2.database.content();

    expect(contentB1, contentB2,
        reason:
            'seed $seed batch $batchIdx policy table content differs between B1 and B2:\nB1:\n$contentB1\n\nB2:\n$contentB2');

    // Compare sync tables exactly
    for (final table in [
      'sync_row',
      'sync_clock',
      'sync_held_envelope',
      'sync_held_cell',
      'sync_superseded',
      'sync_vector',
      'sync_intern',
      'sync_state'
    ]) {
      final norm1 = await _logicalRows(
          securityB1.database, table, await _loadAndNormalizeTable(securityB1.database, securityB1, table));
      final norm2 = await _logicalRows(
          securityB2.database, table, await _loadAndNormalizeTable(securityB2.database, securityB2, table));

      expect(norm1, norm2,
          reason: 'seed $seed batch $batchIdx table $table differs between B1 and B2:\nB1: $norm1\n\nB2: $norm2');
    }
  }

  /// Row ids and clock keys are internal and the per-cell path burns ids on
  /// repeated lookups, so rows are compared by `(table, pk, column)` instead.
  Future<List<Map<String, Object?>>> _logicalRows(
      SyncTestDevice dev, String table, List<Map<String, Object?>> rows) async {
    final memberIds = {securityB1.membership.memberId, securityB2.membership.memberId};
    final rowNames = {
      for (final row in await dev.rows('SELECT id, tbl_id, pk FROM sync_row'))
        row['id'] as int: '${row['tbl_id']}|${memberIds.contains(row['pk']) ? 'RECEIVER_MEMBER' : row['pk']}',
    };
    String cellName(Object? key) => '${rowNames[(key as int) ~/ packedKeyFactor]}#${key % packedKeyFactor}';
    final logical = switch (table) {
      'sync_row' => [
          for (final row in rows) {'row': rowNames[row['id']]},
        ],
      'sync_clock' => [
          for (final row in rows)
            {
              ...row,
              'key': cellName(row['key']),
              'cause_row_id': row['cause_row_id'] == null ? null : rowNames[row['cause_row_id']],
            },
        ],
      'sync_superseded' => [
          for (final row in rows) {...row, 'clock_key': cellName(row['clock_key'])},
        ],
      _ => rows,
    };
    return logical..sort((a, b) => a.toString().compareTo(b.toString()));
  }

  Future<List<Map<String, Object?>>> _loadAndNormalizeTable(
      SyncTestDevice dev, SecurityDevice security, String table) async {
    final rows = await dev.rows('SELECT * FROM $table');
    final internRows = await dev.rows('SELECT id, value FROM sync_intern');
    final internMap = {for (final r in internRows) r['id'] as int: r['value'] as String};

    final senderOrigin = securityA.database.origin;
    final localOrigin = security.database.origin;
    final peerId = security.membership.memberId;

    return [
      for (final row in rows)
        {
          for (final entry in row.entries)
            if (entry.key == 'recorded_at')
              'recorded_at': 0
            else if (table == 'sync_state' && entry.key == 'node_id')
              'node_id': 'LOCAL_NODE'
            else if (table == 'sync_state' && entry.key == 'group_id')
              'group_id': 'GROUP_ID'
            else if (table == 'sync_held_envelope' && entry.key == 'envelope')
              'envelope': const []
            else if (entry.key == 'peer')
              'peer': 'PEER_ID'
            else if (entry.key == 'node' && table == 'sync_held_cell')
              'node': 'SENDER_NODE'
            else if ((entry.key == 'origin_id' || entry.key == 'node_id') && entry.value is int)
              entry.key: internMap[entry.value as int] == localOrigin ||
                      internMap[entry.value as int]?.startsWith('local-origin-') == true
                  ? (entry.key == 'origin_id' ? 'LOCAL_ORIGIN' : 'LOCAL_NODE')
                  : internMap[entry.value as int] == senderOrigin
                      ? 'SENDER_ORIGIN'
                      : (entry.key == 'origin_id' ? 'LOCAL_ORIGIN' : 'LOCAL_NODE')
            else if (entry.value == senderOrigin)
              entry.key: 'SENDER_ORIGIN'
            else if (entry.value == localOrigin)
              entry.key: 'LOCAL_ORIGIN'
            else if (entry.value == peerId ||
                (table == 'sync_intern' && entry.value?.toString().startsWith('node-receiver') == true))
              entry.key: 'RECEIVER_NODE'
            else if (table == 'sync_intern' &&
                entry.key == 'value' &&
                (entry.value?.toString().startsWith('local-node-') == true ||
                    entry.value?.toString().startsWith('local-origin-') == true))
              'value': 'LOCAL_IDENTITY'
            else if (table == 'sync_intern' &&
                entry.key == 'value' &&
                entry.value != 'LOCAL_ORIGIN' &&
                entry.value != 'SENDER_ORIGIN' &&
                entry.value != 'RECEIVER_NODE' &&
                entry.value != 'LOCAL_IDENTITY' &&
                entry.value?.toString().startsWith('local-') != true)
              'value': 'SENDER_NODE'
            else
              entry.key: entry.value,
        }
    ];
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  final singleSeed = Platform.environment['BATCH_EQUIVALENCE_SEED'];
  final seeds = singleSeed != null
      ? [int.parse(singleSeed)]
      : [for (var i = 1; i <= _envInt('BATCH_EQUIVALENCE_SEEDS', 5); i++) i];
  final batchCount = _envInt('BATCH_EQUIVALENCE_COUNT', 200); // 5 * 200 = 1000 batches total

  for (final seed in seeds) {
    test('seed $seed: batch apply equivalence oracle ($batchCount batches)', () async {
      final scratch = await Directory.systemTemp.createTemp('batch_equivalence_');
      addTearDown(() => scratch.delete(recursive: true));

      final run = _EquivalenceRun(seed, batchCount, scratch);
      await run.open();
      addTearDown(() => run.close());

      await run.runBatches();
    });
  }
}
