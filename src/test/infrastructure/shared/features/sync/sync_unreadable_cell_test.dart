// A store that lists a cell but never shows it signed (signing does not take
// effect in what the scan reads) must make the session fail, not spin: the
// scan loop would otherwise retry the same seq forever on microtasks, so no
// timer, not even test timeouts, could fire.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_change_store.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'drift_session_test_support.dart';
import 'sync_security_test_support.dart';

const Duration _sessionDeadline = Duration(seconds: 20);

/// Lists every cell like the real store but without the manifest that signing attaches.
class _UnreadableCellStore extends DriftAsyncSyncStore {
  _UnreadableCellStore(super.changeStore);

  @override
  Future<ScanWindow> scanWindow(String origin, int afterSeq, int count) async {
    final window = await super.scanWindow(origin, afterSeq, count);
    // Yields so a session that keeps retrying lets the test timeout fire.
    await Future<void>.delayed(Duration.zero);
    return ScanWindow(
      cells: [for (final cell in window.cells) StoredCell(cell.record, recordedAt: cell.recordedAt)],
      held: window.held,
      superseded: window.superseded,
      cellsTruncated: window.cellsTruncated,
      heldTruncated: window.heldTruncated,
      supersededTruncated: window.supersededTruncated,
      stamp: window.stamp,
    );
  }
}

void main() {
  late Directory scratch;

  setUp(() async => scratch = await Directory.systemTemp.createTemp('sync-unreadable-'));
  tearDown(() => scratch.delete(recursive: true));

  test('a cell that never shows as signed fails the session instead of spinning', () async {
    final sender = await DriftEngineDevice.open('A', scratch);
    final receiver = await DriftEngineDevice.open('B', scratch);
    addTearDown(sender.close);
    addTearDown(receiver.close);
    await pairDevices(sender.security, receiver.security);
    final unreadable =
        DriftEngineDevice.over(sender.security, store: _UnreadableCellStore(sender.security.database.store));
    await sender.security.database.insertNote('n1', 'held by A');
    final (senderEnd, receiverEnd) = InMemoryTransport.pair();

    final results = await Future.wait([
      unreadable.initiate(senderEnd, receiver.memberId),
      receiver.respond(receiverEnd),
    ]).timeout(_sessionDeadline);

    expect(results.first.isComplete, isFalse, reason: '${results.first}');
  });
}
