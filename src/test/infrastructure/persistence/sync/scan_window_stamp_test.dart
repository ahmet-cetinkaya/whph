// The send scan reuses a read-ahead window only while its change stamp is
// unchanged. Every write that could alter what the window holds must move
// the stamp, including the ones made by triggers, by another connection, and
// after the database was reopened.
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_change_store.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_trigger_generator.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_trigger_installer.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'drift_sync_test_support.dart';

const String _origin = '0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a';
const int _windowSize = 64;
const int _noteCount = 5;
const int _supersededSeq = 3;
const int _supersededClockKey = 1;

Future<SyncTestDevice> _openAt(File file, {bool seed = false}) async {
  final database = AppDatabase.withExecutor(NativeDatabase(file));
  await database.customSelect('SELECT 1').getSingle();
  if (seed) {
    for (final statement in syncInternSeedStatements(nodeValue: 'node-file', originValue: _origin)) {
      await database.customStatement(statement);
    }
    await installSyncTriggers(database);
  }
  return SyncTestDevice('file', database, origin: _origin);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;
  late File file;
  late SyncTestDevice device;
  late DriftAsyncSyncStore store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('scan_window_stamp');
    file = File('${directory.path}/stamp.sqlite');
    device = await _openAt(file, seed: true);
    store = DriftAsyncSyncStore(device.store);
    for (var index = 0; index < _noteCount; index++) {
      await device.insertNote('n$index', 'title $index');
    }
  });

  tearDown(() async {
    await device.close();
    await directory.delete(recursive: true);
  });

  Future<ScanWindow> read() => store.scanWindow(device.origin, 0, _windowSize);

  Future<void> expectMovedBy(String name, Future<void> Function() write) async {
    final window = await read();
    expect(await store.isWindowCurrent(window), isTrue, reason: 'a window is current right after it was read');
    await write();
    expect(await store.isWindowCurrent(window), isFalse, reason: '$name did not move the stamp');
  }

  test('a read does not move the stamp', () async {
    final window = await read();
    await device.rows('SELECT COUNT(*) FROM sync_clock');
    await read();
    expect(await store.isWindowCurrent(window), isTrue);
  });

  test('a repository edit, a re-edit, a soft delete and a hard delete move the stamp', () async {
    await expectMovedBy('edit', () => device.sql("UPDATE note_table SET title = 'x' WHERE id = 'n1'"));
    await expectMovedBy('re-edit', () => device.sql("UPDATE note_table SET title = 'y' WHERE id = 'n1'"));
    await expectMovedBy('soft delete', () => device.sql('UPDATE note_table SET deleted_date = 5 WHERE id = \'n2\''));
    await expectMovedBy('hard delete', () => device.sql("DELETE FROM note_table WHERE id = 'n3'"));
  });

  test('replacing the newest sync_superseded row moves the stamp', () async {
    final originId = (await device.rows("SELECT id FROM sync_intern WHERE value = '$_origin'")).first['id'];
    await device.sql('INSERT INTO sync_superseded (origin_id, origin_seq, clock_key) VALUES (?, ?, ?)',
        [originId, _supersededSeq, _supersededClockKey]);
    await expectMovedBy(
        'replace',
        () => device.sql('INSERT OR REPLACE INTO sync_superseded (origin_id, origin_seq, clock_key) VALUES (?, ?, ?)',
            [originId, _supersededSeq, _supersededClockKey + 1]));
  });

  test('a write by a second connection moves the stamp', () async {
    final second = await _openAt(file);
    addTearDown(second.close);

    await expectMovedBy('second connection', () => second.insertNote('from-second', 'other connection'));
  });

  test('a window read before the database was reopened is not current afterwards', () async {
    final window = await read();
    await device.close();

    device = await _openAt(file);
    store = DriftAsyncSyncStore(device.store);

    expect(await store.isWindowCurrent(window), isFalse);
  });

  test('a window is not current on another database even when its counters match', () async {
    final window = await read();
    final otherDirectory = await Directory.systemTemp.createTemp('scan_window_stamp_other');
    addTearDown(() => otherDirectory.delete(recursive: true));
    final other = await _openAt(File('${otherDirectory.path}/other.sqlite'), seed: true);
    addTearDown(other.close);
    for (var index = 0; index < _noteCount; index++) {
      await other.insertNote('n$index', 'title $index');
    }

    expect(await DriftAsyncSyncStore(other.store).isWindowCurrent(window), isFalse);
  });
}
