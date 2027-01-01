// A row that reaches another device keeps the day it was created on.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/habits/queries/get_habit_query.dart';
import 'package:whph/core/application/features/settings/commands/import_data_command.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/habits/habit_record.dart';
import 'package:whph/core/domain/features/habits/habit_record_status.dart';
import 'package:whph/core/domain/features/habits/habit_time_record.dart';
import 'package:whph/core/domain/features/habits/habit_type.dart';
import 'package:whph/core/domain/features/notes/note.dart';
import 'package:whph/core/domain/features/tags/tag.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_records_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_repository.dart';
import 'package:whph/infrastructure/persistence/features/settings/repositories/drift_settings_repository.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_change_store.dart';
import 'package:whph/infrastructure/persistence/features/sync/services/sync_upgrade_job.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/main.mapper.g.dart' show initializeJsonMapper;
import 'package:whph_sync_core/whph_sync_core.dart';

import '../../../core/application/features/settings/commands/import_export_test_support.dart';
import 'drift_sync_test_support.dart';

const _habitId = 'bad-habit';

/// A clock older than any a device writes during the test.
const _oldClock = 1 << 16;
final _remoteOrigin = OriginId(List<int>.generate(16, (i) => 0xA0 + i));
const _datedRows = {
  'habit_table': _habitId,
  'habit_time_record_table': 'habit-time',
  'tag_table': 'tag',
  'task_table': 'task',
  'note_table': 'note',
};

/// What the sync of 0.24.x dated on arrival; it kept the dates of time records.
const _datedOnArrivalByEarlierSync = ['habit_table', 'tag_table', 'task_table', 'note_table'];

void main() {
  setUpAll(initializeJsonMapper);

  late SyncTestDevice first;
  late SyncTestDevice second;

  setUp(() async {
    first = await SyncTestDevice.open('first');
    second = await SyncTestDevice.open('second');
  });

  tearDown(() async {
    await first.close();
    await second.close();
  });

  test('a device that receives an old bad habit shows the same creation dates, statistics and streaks', () async {
    await _seedOldRows(first);

    await pullChanges(first, second);

    await _expectSameHistory(first, second);
  });

  test('rows of an earlier version keep the earliest creation date on both devices after the upgrade', () async {
    await _withoutCapture(first, () => _seedOldRows(first));
    await _withoutCapture(second, () async {
      await _seedOldRows(second);
      // The earlier sync stored the arrival time as the creation date of the second device.
      for (final table in _datedOnArrivalByEarlierSync) {
        await second.sql('UPDATE $table SET created_date = created_date + ${const Duration(days: 35).inSeconds}');
      }
    });
    final original = await _createdDates(first);
    for (final device in [first, second]) {
      await device.sql("UPDATE sync_state SET upgrade_phase = 'bootstrap', upgrade_cursor = NULL");
      await SyncUpgradeJob(device.db).run();
    }

    await syncAllDevices([first, second]);

    expect(await _createdDates(first), original);
    expect(await _createdDates(second), original);
  });

  test('a held creation date with an older clock still replaces a later one at the retry', () async {
    await _seedOldRows(second);
    final earlier = await _noteCreatedDate(second) - const Duration(days: 35).inSeconds;
    final change = _noteCell('created_date', earlier, seq: 1);
    final store = DriftAsyncSyncStore(second.store);

    expect(await store.isSuperseded(_held(change)), isFalse);
    await _applyThroughPort(store, change);

    expect(await _noteCreatedDate(second), earlier);
  });

  test('a row dated on arrival takes the creation date of a peer, even a later one', () async {
    final store = DriftAsyncSyncStore(second.store);
    await _applyThroughPort(store, _noteCell(CellKey.existenceCol, null, seq: 1));
    await _applyThroughPort(store, _noteCell('title', 'Door', seq: 2));
    final later = await _noteCreatedDate(second) + const Duration(days: 1).inSeconds;

    await _applyThroughPort(store, _noteCell('created_date', later, seq: 3));

    expect(await _noteCreatedDate(second), later);
  });

  test('the creation dates of a restored backup reach the other device', () async {
    AppDatabase.setInstanceForTesting(first.db);
    await importBackup(readBackup024(), ImportStrategy.replace);

    await pullChanges(first, second);

    for (final table in ['habit_table', 'tag_table', 'task_table', 'note_table']) {
      final sql = 'SELECT id, created_date FROM $table ORDER BY id';
      expect(await second.rows(sql), await first.rows(sql), reason: table);
    }
  });
}

Change _noteCell(String column, Object? value, {required int seq}) => Change(
      groupId: GroupId(Uint8List(16)),
      tbl: 'note_table',
      pk: 'note',
      col: column,
      value: ChangeValue.of(value),
      hlc: _oldClock + seq,
      node: 'remote-node',
      origin: _remoteOrigin,
      originSeq: seq,
    );

OriginManifest _manifest() =>
    OriginManifest(origin: _remoteOrigin, fromSeq: 0, toSeq: 3, hashes: const [], sig: Uint8List(64));

/// [change] as it waits for a key before the retry.
HeldEnvelope _held(Change change) => HeldEnvelope(
      envelope: ChangeEnvelope.forChange(change,
          epoch: EpochId(1, 'remote-node'), nonce: Uint8List(envelopeNonceLength), ciphertext: Uint8List(0)),
      manifest: _manifest(),
      reason: HeldReason.missingKey,
      recordedAt: 0,
    );

Future<void> _applyThroughPort(DriftAsyncSyncStore store, Change change) async {
  final outcome = await store.inTransaction(() => store.applyRemote(change, _manifest(), nowMs: 0));
  expect(outcome, ApplyOutcome.applied);
}

Future<int> _noteCreatedDate(SyncTestDevice device) async =>
    (await device.rows("SELECT created_date FROM note_table WHERE id = 'note'")).single['created_date']! as int;

/// Writes rows the way a version without sync capture left them.
Future<void> _withoutCapture(SyncTestDevice device, Future<void> Function() write) async {
  await device.sql('UPDATE sync_state SET apply_mode = 1');
  await write();
  await device.sql('UPDATE sync_state SET apply_mode = 0');
}

Future<void> _expectSameHistory(SyncTestDevice source, SyncTestDevice receiver) async {
  expect(await _createdDates(receiver), await _createdDates(source));
  final original = await _statisticsOf(source);
  expect(original.topStreaks.map((streak) => streak.days), contains(19));
  expect(_figures(await _statisticsOf(receiver)), _figures(original));
}

Future<void> _seedOldRows(SyncTestDevice device) async {
  AppDatabase.setInstanceForTesting(device.db);
  final today = DateTime.now();
  DateTime daysAgo(int days) => DateTime(today.year, today.month, today.day - days, 12);
  await DriftHabitRepository().addKeepingDates(
      Habit(id: _habitId, createdDate: daysAgo(40), name: 'Smoking', description: '', type: HabitType.bad));
  for (final (id, days) in [('slip', 30), ('second-slip', 10)]) {
    await DriftHabitRecordRepository().addKeepingDates(HabitRecord(
        id: id,
        createdDate: daysAgo(days),
        habitId: _habitId,
        occurredAt: daysAgo(days),
        status: HabitRecordStatus.notDone));
  }
  // Without occurredAt the time statistics place a record by its creation date.
  await DriftHabitTimeRecordRepository()
      .addKeepingDates(HabitTimeRecord(id: 'habit-time', createdDate: daysAgo(20), habitId: _habitId, duration: 60));
  await DriftTagRepository().addKeepingDates(Tag(id: 'tag', createdDate: daysAgo(40), name: 'Home'));
  await DriftTaskRepository().addKeepingDates(Task(id: 'task', createdDate: daysAgo(40), title: 'Fix the door'));
  await DriftNoteRepository().addKeepingDates(Note(id: 'note', createdDate: daysAgo(40), title: 'Door'));
}

Future<Map<String, Object?>> _createdDates(SyncTestDevice device) async => {
      for (final MapEntry(key: table, value: id) in _datedRows.entries)
        table: (await device.rows("SELECT created_date FROM $table WHERE id = '$id'")).single['created_date'],
    };

Future<HabitStatistics> _statisticsOf(SyncTestDevice device) async {
  AppDatabase.setInstanceForTesting(device.db);
  final handler = GetHabitQueryHandler(
    habitRepository: DriftHabitRepository(),
    habitRecordRepository: DriftHabitRecordRepository(),
    settingsRepository: DriftSettingRepository(),
  );
  return (await handler.call(GetHabitQuery(id: _habitId))).statistics;
}

List<Object?> _figures(HabitStatistics statistics) => [
      statistics.overallScore,
      statistics.monthlyScore,
      statistics.yearlyScore,
      statistics.totalRecords,
      [for (final month in statistics.monthlyScores) (month.key, month.value)],
      [for (final streak in statistics.topStreaks) (streak.startDate, streak.endDate, streak.days)],
      statistics.yearlyFrequency,
    ];
