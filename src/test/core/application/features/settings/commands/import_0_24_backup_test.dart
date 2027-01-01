import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/settings/commands/import_data_command.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_records_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_tags_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/settings/repositories/drift_settings_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/main.mapper.g.dart' show initializeJsonMapper;

import 'import_export_test_support.dart';

void main() {
  setUpAll(initializeJsonMapper);

  for (final strategy in ImportStrategy.values) {
    test('a 0.24.4 backup imports every item with its links and dates ($strategy)', () async {
      openEmptyDatabase();

      await importBackup(readBackup024(), strategy);

      final exported = await readItems(readBackup024());
      final restored = await readItems(await exportBackup());
      for (final MapEntry(key: kind, value: items) in exported.entries) {
        if (kind == 'syncDevices') continue;
        expect(restored[kind]?.keys, unorderedEquals(items.keys), reason: kind);
        for (final MapEntry(key: id, value: item) in items.entries) {
          for (final date in ['createdDate', 'modifiedDate']) {
            expect(momentOf(restored[kind]![id]![date]), momentOf(item[date]), reason: '$kind $date');
          }
        }
      }

      final tags = await DriftTagRepository().getAll();
      final tagIds = {for (final tag in tags) tag.name: tag.id};
      expect(tagIds.keys, unorderedEquals(['Garden', 'Finance']));

      final tasks = await DriftTaskRepository().getAll();
      final taskByTitle = {for (final task in tasks) task.title: task};
      expect(taskByTitle.keys,
          unorderedEquals(['Paint the fence', 'File the tax form', 'Sand the boards', 'Buy white paint']));
      final fence = taskByTitle['Paint the fence']!;
      final sanding = taskByTitle['Sand the boards']!;
      final paint = taskByTitle['Buy white paint']!;
      expect(sanding.parentTaskId, fence.id);
      expect(paint.parentTaskId, fence.id);
      expect(fence.parentTaskId, isNull);
      expect(tasks.where((task) => task.completedAt != null).map((task) => task.title), ['Sand the boards']);
      expect((tasks..sort((a, b) => a.order.compareTo(b.order))).map((task) => task.title),
          ['Paint the fence', 'Sand the boards', 'File the tax form', 'Buy white paint']);

      final taskTags = await DriftTaskTagRepository().getAll();
      expect(
          taskTags.map((link) => (link.taskId, link.tagId)),
          unorderedEquals([
            for (final task in [fence, sanding, paint]) (task.id, tagIds['Garden'])
          ]));

      final taskTime = await DriftTaskTimeRecordRepository().getAll();
      expect(taskTime.map((record) => (record.taskId, record.duration)),
          unorderedEquals([(fence.id, 180), (sanding.id, 1200)]));

      final habit = (await DriftHabitRepository().getAll()).single;
      expect(habit.name, 'Water the plants');
      final habitTag = (await DriftHabitTagRepository().getAll()).single;
      expect((habitTag.habitId, habitTag.tagId), (habit.id, tagIds['Garden']));
      final habitRecords = await DriftHabitRecordRepository().getAll();
      expect(habitRecords.map((record) => (record.habitId, record.status.name)),
          [(habit.id, 'complete'), (habit.id, 'complete')]);
      expect(habitRecords.map((record) => record.occurredAt.toUtc()),
          unorderedEquals([DateTime(2026, 12, 24).toUtc(), DateTime(2026, 12, 30).toUtc()]));
      final habitTime = await DriftHabitTimeRecordRepository().getAll();
      expect(habitTime.map((record) => (record.habitId, record.duration)), [(habit.id, 600), (habit.id, 600)]);

      final note = (await DriftNoteRepository().getAll()).single;
      expect((note.title, note.content), ('Paint colours', 'White, not cream. Buy 2 litres.'));
      final noteTag = (await DriftNoteTagRepository().getAll()).single;
      expect((noteTag.noteId, noteTag.tagId), (note.id, tagIds['Finance']));

      expect(await DriftSettingRepository().getAll(), hasLength(6));
    });
  }
}
