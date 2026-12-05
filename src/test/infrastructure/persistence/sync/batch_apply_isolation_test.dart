// A received batch applies each item in its own savepoint: a failing item
// rolls back only itself, and nothing it created (row ids, interned ids, the
// clock) is reused by a later item of the same batch.
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_change_store.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'drift_sync_test_support.dart';

const int _failingStep = 9;
const int _baseWallMs = 1767225600000;
const int _hlcBits = 16;

// Fails the clock write of the item with the marked clock, after the item has
// created its row and interned ids.
final String _failingClockTrigger = '''
  CREATE TRIGGER fail_on_marked_clock BEFORE INSERT ON sync_clock
  WHEN NEW.hlc = ${((_baseWallMs + _failingStep) << _hlcBits)}
  BEGIN SELECT RAISE(ABORT, 'forced failure'); END''';
const int _manifestLastSeq = 5;
const String _remoteNode = 'remote-node';
const String _rolledBackNode = 'rolled-back-node';

OriginId _remoteOrigin() => OriginId(List<int>.generate(16, (i) => 0xA0 + i));

int _hlc(int step) => ((_baseWallMs + step) << _hlcBits);

Change _noteCell(String pk, String column, String value,
        {required int seq, required int hlc, String node = _remoteNode}) =>
    Change(
      groupId: GroupId(Uint8List(16)),
      tbl: 'note_table',
      pk: pk,
      col: column,
      value: ChangeValue.of(value),
      hlc: hlc,
      node: node,
      origin: _remoteOrigin(),
      originSeq: seq,
    );

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late SyncTestDevice device;
  late DriftAsyncSyncStore store;
  late OriginManifest manifest;

  setUp(() async {
    device = await SyncTestDevice.open('receiver');
    store = DriftAsyncSyncStore(device.store);
    manifest = OriginManifest(
        origin: _remoteOrigin(), fromSeq: 0, toSeq: _manifestLastSeq, hashes: const [], sig: Uint8List(64));
    await device.sql(_failingClockTrigger);
  });

  tearDown(() => device.close());

  Future<List<ApplyOutcome>> applyBatch(List<Change> changes) => store.inTransaction(
      () => store.applyRemoteBatch([for (final change in changes) (change: change, manifest: manifest)], nowMs: 0));

  // The first cell of 'rolled-back' creates its row and interns its node, then
  // fails on its clock write; the cells after it name the same row and node.
  List<Change> failingBatch() => [
        _noteCell('kept', 'title', 'first', seq: 1, hlc: _hlc(1)),
        _noteCell('kept', 'content', 'body', seq: 2, hlc: _hlc(2)),
        _noteCell('rolled-back', 'title', 'lost', seq: 3, hlc: _hlc(_failingStep), node: _rolledBackNode),
        _noteCell('rolled-back', 'title', 'kept-too', seq: 4, hlc: _hlc(4), node: _rolledBackNode),
        _noteCell('rolled-back', 'content', 'body', seq: 5, hlc: _hlc(5), node: _rolledBackNode),
      ];

  test('a failing item rolls back only itself and a later item of the same row still applies', () async {
    final outcomes = await applyBatch(failingBatch());

    expect(outcomes[2], ApplyOutcome.failed);
    expect([outcomes[0], outcomes[1], outcomes[3], outcomes[4]], everyElement(ApplyOutcome.applied));
    expect(await device.count('SELECT COUNT(*) FROM sync_clock'), 4, reason: 'every item but the failed one is stored');
    final orphans = await device
        .count('SELECT COUNT(*) FROM sync_clock c LEFT JOIN sync_row r ON r.id = c.key / 256 WHERE r.id IS NULL');
    expect(orphans, 0, reason: 'a clock row points at a sync_row id that was rolled back');
    final unresolved = await device
        .count('SELECT COUNT(*) FROM sync_clock c LEFT JOIN sync_intern n ON n.id = c.node_id WHERE n.id IS NULL');
    expect(unresolved, 0, reason: 'a clock row points at an interned id that was rolled back');
  });

  test('a failed item does not raise the stored clock', () async {
    await applyBatch(failingBatch());

    final stored = await device.rows('SELECT hlc FROM sync_state');
    expect(stored.single['hlc'], _hlc(5));
  });

  test('the result equals applying the same items one by one', () async {
    final changes = failingBatch();
    final single = await SyncTestDevice.open('single');
    addTearDown(single.close);
    await single.sql(_failingClockTrigger);
    final singleStore = DriftAsyncSyncStore(single.store);
    final oneByOne = await singleStore.inTransaction(() async => [
          for (final change in changes) await singleStore.applyRemote(change, manifest, nowMs: 0),
        ]);

    expect(await applyBatch(changes), oneByOne);
    expect(await device.rows('SELECT hlc FROM sync_state'), await single.rows('SELECT hlc FROM sync_state'));
    expect(await device.rows('SELECT tbl_id, pk FROM sync_row ORDER BY id'),
        await single.rows('SELECT tbl_id, pk FROM sync_row ORDER BY id'));
  });

  test('removeHeldAll removes the listed envelopes only, across more than one statement chunk', () async {
    const heldCount = 450;
    const keptSeq = 7;
    for (var seq = 1; seq <= heldCount; seq++) {
      await store.putHeld(HeldEnvelope(
        envelope: ChangeEnvelope(
          tbl: 'note_table',
          pk: 'held-$seq',
          col: 'title',
          hlc: _hlc(1),
          node: _remoteNode,
          origin: _remoteOrigin(),
          originSeq: seq,
          epoch: EpochId(1, 'member'),
          nonce: Uint8List(24),
          ciphertext: Uint8List(20),
        ),
        manifest:
            OriginManifest(origin: _remoteOrigin(), fromSeq: 0, toSeq: heldCount, hashes: const [], sig: Uint8List(64)),
        reason: HeldReason.applyFailed,
        recordedAt: 0,
      ));
    }

    await store.removeHeldAll([
      for (var seq = 1; seq <= heldCount; seq++)
        if (seq != keptSeq) (_remoteOrigin().hex, seq),
    ]);

    final remaining = await device.rows('SELECT origin_seq FROM sync_held_envelope');
    expect([for (final row in remaining) row['origin_seq']], [keptSeq]);
  });
}
