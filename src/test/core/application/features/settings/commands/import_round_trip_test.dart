import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/habits/queries/get_habit_query.dart';
import 'package:whph/core/application/features/settings/commands/import_data_command.dart';
import 'package:whph/core/application/shared/services/compression_service.dart';
import 'package:whph/core/domain/features/app_usages/app_usage.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_ignore_rule.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_tag.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_tag_rule.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_time_record.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/habits/habit_record.dart';
import 'package:whph/core/domain/features/habits/habit_record_status.dart';
import 'package:whph/core/domain/features/habits/habit_tag.dart';
import 'package:whph/core/domain/features/habits/habit_time_record.dart';
import 'package:whph/core/domain/features/habits/habit_type.dart';
import 'package:whph/core/domain/features/notes/note.dart';
import 'package:whph/core/domain/features/notes/note_tag.dart';
import 'package:whph/core/domain/features/settings/setting.dart';
import 'package:whph/core/domain/features/tags/tag.dart';
import 'package:whph/core/domain/features/tags/tag_tag.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/core/domain/features/tasks/task_status.dart';
import 'package:whph/core/domain/features/tasks/task_tag.dart';
import 'package:whph/core/domain/features/tasks/task_time_record.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_ignore_rule_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_tag_rule_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_records_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_tags_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/settings/repositories/drift_settings_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_status_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/main.mapper.g.dart' show initializeJsonMapper;

import 'import_export_test_support.dart';

final _created = DateTime.utc(2025, 3, 1, 8, 30, 15);
final _modified = DateTime.utc(2025, 4, 2, 9, 45, 30);

const _tables = [
  'app_usage_ignore_rule_table',
  'app_usage_table',
  'app_usage_tag_rule_table',
  'app_usage_tag_table',
  'app_usage_time_record_table',
  'habit_record_table',
  'habit_table',
  'habit_tag_table',
  'habit_time_record_table',
  'note_table',
  'note_tag_table',
  'setting_table',
  'tag_table',
  'tag_tag_table',
  'task_status_table',
  'task_table',
  'task_tag_table',
  'task_time_record_table',
];

void main() {
  setUpAll(initializeJsonMapper);

  for (final strategy in ImportStrategy.values) {
    test('every kind of item comes back from a backup of this version as it was exported ($strategy)', () async {
      await _seedEveryKind(openEmptyDatabase());
      final backup = await exportBackup();
      final exported = await readItems(backup);

      openEmptyDatabase();
      await importBackup(backup, strategy);
      final restored = await readItems(await exportBackup());

      for (final MapEntry(key: kind, value: items) in exported.entries) {
        final seeded = items.values.where((item) => (item['id'] as String).startsWith('seed-'));
        expect(seeded, isNotEmpty, reason: 'nothing of kind $kind was seeded');
        for (final item in seeded) {
          expect(momentOf(item['createdDate']), _created, reason: kind);
          expect(momentOf(item['modifiedDate']), _modified, reason: kind);
        }
        // An import renumbers list ranks, so only the rank itself may differ.
        expect(_withoutRank(restored[kind]!), _withoutRank(items), reason: kind);
      }
    });
  }

  test('an old bad habit keeps its statistics and streaks through export and import', () async {
    openEmptyDatabase();
    final today = DateTime.now();
    DateTime daysAgo(int days) => DateTime(today.year, today.month, today.day - days, 12);
    final habitRepository = DriftHabitRepository();
    await habitRepository.addKeepingDates(
        Habit(id: 'seed-bad-habit', createdDate: daysAgo(40), name: 'Smoking', description: '', type: HabitType.bad));
    for (final days in [30, 10]) {
      await DriftHabitRecordRepository().add(HabitRecord(
          id: 'seed-slip-$days',
          createdDate: daysAgo(days),
          habitId: 'seed-bad-habit',
          occurredAt: daysAgo(days),
          status: HabitRecordStatus.notDone));
    }
    final before = await _statisticsOf('seed-bad-habit');
    final backup = await exportBackup();

    openEmptyDatabase();
    await importBackup(backup, ImportStrategy.replace);

    final after = await _statisticsOf('seed-bad-habit');
    expect(after.topStreaks.map((streak) => streak.days), contains(19));
    expect(_figures(after), _figures(before));
  });

  test('an item exported without a creation date is created at the import', () async {
    openEmptyDatabase();
    final data = json.decode(await CompressionService().extractFromWhphFile(readBackup024())) as Map<String, dynamic>;
    final tag = (data['tags'] as List).first as Map<String, dynamic>..remove('createdDate');
    final start = DateTime.now().toUtc().subtract(const Duration(seconds: 1));

    await importBackup(await _backupOf(data), ImportStrategy.replace);

    final restored = await DriftTagRepository().getById(tag['id'] as String);
    expect(restored!.createdDate.toUtc().isAfter(start), isTrue);
  });

  test('a merge keeps the creation date of an existing item when the file has none', () async {
    openEmptyDatabase();
    await importBackup(readBackup024(), ImportStrategy.replace);
    final data = json.decode(await CompressionService().extractFromWhphFile(readBackup024())) as Map<String, dynamic>;
    final tag = (data['tags'] as List).first as Map<String, dynamic>;
    final createdDate = momentOf(tag.remove('createdDate'));

    await importBackup(await _backupOf(data), ImportStrategy.merge);

    final restored = await DriftTagRepository().getById(tag['id'] as String);
    expect(restored!.createdDate.toUtc(), createdDate);
  });

  test('a merge keeps the earlier creation date of an existing item, as sync does', () async {
    openEmptyDatabase();
    await importBackup(readBackup024(), ImportStrategy.replace);
    final data = json.decode(await CompressionService().extractFromWhphFile(readBackup024())) as Map<String, dynamic>;
    final tag = (data['tags'] as List).first as Map<String, dynamic>;
    final createdDate = momentOf(tag['createdDate'])!;
    tag['createdDate'] = createdDate.add(const Duration(days: 30)).toIso8601String();

    await importBackup(await _backupOf(data), ImportStrategy.merge);

    final restored = await DriftTagRepository().getById(tag['id'] as String);
    expect(restored!.createdDate.toUtc(), createdDate);
  });

  test('a merge brings back the items of the backup that were deleted since', () async {
    final database = openEmptyDatabase();
    await importBackup(readBackup024(), ImportStrategy.replace);
    const tables = ['task_table', 'task_tag_table', 'task_time_record_table', 'tag_table'];
    for (final table in tables) {
      await database.customStatement('UPDATE $table SET deleted_date = ?', [_modified.millisecondsSinceEpoch ~/ 1000]);
    }

    await importBackup(readBackup024(), ImportStrategy.merge);

    for (final table in tables) {
      final deleted = await database.customSelect('SELECT id FROM $table WHERE deleted_date IS NOT NULL').get();
      expect(deleted, isEmpty, reason: table);
    }
  });
}

Future<Uint8List> _backupOf(Map<String, dynamic> data) async =>
    Uint8List.fromList(await CompressionService().createWhphFile(json.encode(data)));

Map<String, Map<String, dynamic>> _withoutRank(Map<String, Map<String, dynamic>> items) =>
    {for (final MapEntry(key: id, value: item) in items.entries) id: Map.of(item)..remove('order')};

Future<HabitStatistics> _statisticsOf(String habitId) async {
  final handler = GetHabitQueryHandler(
    habitRepository: DriftHabitRepository(),
    habitRecordRepository: DriftHabitRecordRepository(),
    settingsRepository: DriftSettingRepository(),
  );
  return (await handler.call(GetHabitQuery(id: habitId))).statistics;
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

/// Adds one row or more of every kind, then dates all rows in the past.
Future<void> _seedEveryKind(AppDatabase database) async {
  final now = DateTime.now().toUtc();
  await DriftTagRepository().add(Tag(id: 'seed-tag', createdDate: now, name: 'Home'));
  await DriftTagRepository().add(Tag(id: 'seed-other-tag', createdDate: now, name: 'Work'));
  await DriftTagTagRepository()
      .add(TagTag(id: 'seed-tag-tag', createdDate: now, primaryTagId: 'seed-tag', secondaryTagId: 'seed-other-tag'));
  await DriftAppUsageRepository().add(AppUsage(id: 'seed-app', createdDate: now, name: 'editor'));
  await DriftAppUsageTagRepository()
      .add(AppUsageTag(id: 'seed-app-tag', createdDate: now, appUsageId: 'seed-app', tagId: 'seed-tag'));
  await DriftAppUsageTimeRecordRepository().add(AppUsageTimeRecord(
      id: 'seed-app-time', createdDate: now, appUsageId: 'seed-app', duration: 60, usageDate: _created));
  await DriftAppUsageTagRuleRepository()
      .add(AppUsageTagRule(id: 'seed-tag-rule', createdDate: now, pattern: 'edit.*', tagId: 'seed-tag'));
  await DriftAppUsageIgnoreRuleRepository()
      .add(AppUsageIgnoreRule(id: 'seed-ignore-rule', createdDate: now, pattern: 'idle'));
  await DriftHabitRepository().add(Habit(id: 'seed-habit', createdDate: now, name: 'Stretch', description: ''));
  await DriftHabitRecordRepository()
      .add(HabitRecord(id: 'seed-habit-record', createdDate: now, habitId: 'seed-habit', occurredAt: _created));
  await DriftHabitTimeRecordRepository()
      .add(HabitTimeRecord(id: 'seed-habit-time', habitId: 'seed-habit', duration: 60, createdDate: now));
  await DriftHabitTagRepository()
      .add(HabitTag(id: 'seed-habit-tag', createdDate: now, habitId: 'seed-habit', tagId: 'seed-tag'));
  await DriftTaskStatusRepository().add(TaskStatus(id: 'seed-status', createdDate: now, name: 'Waiting'));
  await DriftTaskRepository().add(Task(id: 'seed-task', createdDate: now, title: 'Fix the door'));
  await DriftTaskTagRepository()
      .add(TaskTag(id: 'seed-task-tag', createdDate: now, taskId: 'seed-task', tagId: 'seed-tag'));
  await DriftTaskTimeRecordRepository()
      .add(TaskTimeRecord(id: 'seed-task-time', taskId: 'seed-task', duration: 60, createdDate: now));
  await DriftSettingRepository().add(
      Setting(id: 'seed-setting', createdDate: now, key: 'SEED', value: 'value', valueType: SettingValueType.string));
  await DriftNoteRepository().add(Note(id: 'seed-note', createdDate: now, title: 'Door'));
  await DriftNoteTagRepository()
      .add(NoteTag(id: 'seed-note-tag', createdDate: now, noteId: 'seed-note', tagId: 'seed-tag'));

  for (final table in _tables) {
    // add() sets the creation date to now, so the old dates are written afterwards.
    await database.customStatement('UPDATE $table SET created_date = ?, modified_date = ?',
        [_created.millisecondsSinceEpoch ~/ 1000, _modified.millisecondsSinceEpoch ~/ 1000]);
  }
}
