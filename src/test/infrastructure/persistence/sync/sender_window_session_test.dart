// A local edit made while a long send is under way must not leave the old
// version of the edited cell in the stream: the send scan reads ahead in a
// window and has to notice that the window went stale.
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import '../../shared/features/sync/drift_session_test_support.dart';
import '../../shared/features/sync/sync_security_test_support.dart';

const int _noteCount = 100;
const int _batchChanges = 40;
const int _editedNote = 30;

Future<Set<String>> _versionsOf(SecurityDevice device, String noteId) async => {
      for (final row in await device.database.rows(
          "SELECT c.origin_seq AS seq FROM sync_clock c JOIN sync_row r ON r.id = c.key / 256 WHERE r.pk = '$noteId'"))
        '${device.database.origin}#${row['seq']}',
    };

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory scratch;
  late SecurityDevice sender;
  late SecurityDevice receiver;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('sender_window_session');
    sender = await SecurityDevice.open('sender', scratch);
    receiver = await SecurityDevice.open('receiver', scratch);
    await pairDevices(sender, receiver);
  });

  tearDown(() async {
    await sender.close();
    await receiver.close();
    await scratch.delete(recursive: true);
  });

  test('an edit between two batches of a long send is never sent as its old version', () async {
    for (var index = 0; index < _noteCount; index++) {
      await sender.database.insertNote('n$index', 'title $index');
    }
    final editedId = 'n$_editedNote';
    final versionsBefore = await _versionsOf(sender, editedId);
    var edited = false;
    final senderEngine =
        DriftEngineDevice.over(sender, config: SyncEngineConfig(maxBatchChanges: _batchChanges, delay: (_) async {}),
            hooks: SessionHooks(afterBatchSent: (_) {
      if (edited) return;
      edited = true;
      sender.database.sql("UPDATE note_table SET title = 'edited', content = 'edited' WHERE id = '$editedId'");
    }));
    final receiverEngine = DriftEngineDevice.over(receiver);

    final (initiatorEnd, responderEnd) = InMemoryTransport.pair();
    final results = await Future.wait([
      senderEngine.initiate(initiatorEnd, receiverEngine.memberId),
      receiverEngine.respond(responderEnd),
    ]);

    expect(results.first.exchanged, isTrue);
    expect(edited, isTrue, reason: 'the send had fewer than two batches, so the edit never happened mid-send');
    final supersededVersions = versionsBefore.difference(await _versionsOf(sender, editedId));
    expect(supersededVersions, isNotEmpty, reason: 'the edit did not supersede any version of $editedId');
    final staleSent = results.first.stats.sentVersions.where(supersededVersions.contains).toList();
    expect(staleSent, isEmpty, reason: 'sent the superseded version(s) $staleSent of $editedId');
  });
}
