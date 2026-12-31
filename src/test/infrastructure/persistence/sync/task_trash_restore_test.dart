import 'dart:io';

import 'package:acore/acore.dart' show CustomOrder, SortDirection;
import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/tasks/commands/delete_task_command.dart';
import 'package:whph/core/application/features/tasks/commands/restore_task_trash_entry_command.dart';
import 'package:whph/core/application/features/tasks/commands/undo_task_deletion_command.dart';
import 'package:whph/core/application/features/tasks/models/task_query_filter.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_task_tags_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_trash_query.dart';
import 'package:whph/core/application/features/tasks/services/task_trash_grouping.dart';
import 'package:whph/core/domain/features/tags/tag.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/core/domain/features/tasks/task_status_constants.dart';
import 'package:whph/core/domain/features/tasks/task_tag.dart';
import 'package:whph/core/domain/features/tasks/task_time_record.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_trash_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_cascade_service.dart';
import 'package:whph/infrastructure/persistence/shared/services/drift_application_transaction_service.dart';

import '../../shared/features/sync/sync_security_test_support.dart';

/// The Trash over a real database, on the deleting device and on a paired one.
void main() {
  late Directory scratch;
  late SecurityDevice a;
  late SecurityDevice b;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('task-trash-');
    a = await SecurityDevice.open('A', scratch);
    b = await SecurityDevice.open('B', scratch);
    await pairDevices(a, b);
  });

  tearDown(() async {
    await a.close();
    await b.close();
    await scratch.delete(recursive: true);
  });

  DriftTaskRepository tasksOf(SecurityDevice device) => DriftTaskRepository.withDatabase(device.database.db);
  DriftTaskTagRepository tagsOf(SecurityDevice device) => DriftTaskTagRepository.withDatabase(device.database.db);
  DriftTaskTimeRecordRepository recordsOf(SecurityDevice device) =>
      DriftTaskTimeRecordRepository.withDatabase(device.database.db);

  Future<void> addTask(String id, {String? parentId, String? statusId, DateTime? completedAt}) => tasksOf(a).add(Task(
      id: id,
      createdDate: DateTime.utc(2026),
      title: id,
      parentTaskId: parentId,
      statusId: statusId,
      completedAt: completedAt));

  Future<void> addTagAndTime(String taskId, String suffix) async {
    await tagsOf(a).add(TaskTag(id: 'tag-$suffix', createdDate: DateTime.utc(2026), taskId: taskId, tagId: suffix));
    await recordsOf(a)
        .add(TaskTimeRecord(id: 'time-$suffix', createdDate: DateTime.utc(2026), taskId: taskId, duration: 60));
  }

  Future<void> delete(SecurityDevice device, String taskId) => DeleteTaskCommandHandler(
        taskRepository: tasksOf(device),
        taskTagRepository: tagsOf(device),
        taskTimeRecordRepository: recordsOf(device),
        syncCascadeService: DriftSyncCascadeService(device.database.db),
      )(DeleteTaskCommand(id: taskId));

  Future<List<TaskTrashEntry>> trashOf(SecurityDevice device) async => (await GetTaskTrashQueryHandler(
        trashRepository: DriftTaskTrashRepository.withDatabase(device.database.db),
      )(GetTaskTrashQuery()))
          .entries;

  Future<bool> restore(SecurityDevice device, String taskId) async => (await RestoreTaskTrashEntryCommandHandler(
        trashRepository: DriftTaskTrashRepository.withDatabase(device.database.db),
        undoHandler: UndoTaskDeletionCommandHandler(
          taskRepository: tasksOf(device),
          taskTagRepository: tagsOf(device),
          taskTimeRecordRepository: recordsOf(device),
          transactions: DriftApplicationTransactionService(device.database.db),
        ),
      )(RestoreTaskTrashEntryCommand(taskId: taskId)))
          .wasOldDeletion;

  Future<List<String>> liveIds(SecurityDevice device) async => [
        for (final table in ['task_table', 'task_tag_table', 'task_time_record_table'])
          for (final row in await device.database.rows('SELECT id FROM $table WHERE deleted_date IS NULL ORDER BY id'))
            '${row['id']}',
      ];

  Future<List<String>> topLevelIds(SecurityDevice device) async =>
      (await tasksOf(device).getListWithOptions(pageIndex: 0, pageSize: 100)).items.map((task) => task.id).toList()
        ..sort();

  test('a deletion restored on the other device comes back on both', () async {
    await addTask('root');
    await addTask('child', parentId: 'root');
    await addTagAndTime('root', 'root');
    await addTagAndTime('child', 'child');
    await syncDevices(a, b);
    final before = await liveIds(a);
    await delete(a, 'root');
    await syncDevices(a, b);

    final entry = (await trashOf(b)).single;
    expect(entry.task.id, 'root');
    expect(entry.members.map((member) => member.id), ['child', 'root']);
    expect(await restore(b, 'root'), isFalse);
    await syncDevices(a, b);

    expect(await liveIds(b), before);
    expect(await liveIds(a), before);
    expect(await trashOf(a), isEmpty);
  });

  test('what was removed on its own stays removed and keeps its own entry', () async {
    await addTask('parent');
    await addTask('subtask', parentId: 'parent');
    await addTagAndTime('parent', 'kept');
    await addTagAndTime('parent', 'dropped');
    await tagsOf(a).delete((await tagsOf(a).getById('tag-dropped'))!);
    await delete(a, 'subtask');
    await delete(a, 'parent');

    expect((await trashOf(a)).map((entry) => entry.task.id), unorderedEquals(['parent', 'subtask']));
    await restore(a, 'parent');

    expect(await liveIds(a), ['parent', 'tag-kept', 'time-dropped', 'time-kept']);
    expect((await trashOf(a)).single.task.id, 'subtask');
  });

  test('a subtask restored while its parent is deleted shows at the top level', () async {
    await addTask('parent');
    await addTask('subtask', parentId: 'parent');
    await delete(a, 'subtask');
    await delete(a, 'parent');

    await restore(a, 'subtask');
    expect(await topLevelIds(a), ['subtask']);

    await restore(a, 'parent');
    expect(await topLevelIds(a), ['parent']);
  });

  test('a deletion without a recorded cause takes what was deleted with it within a minute', () async {
    await addTask('root');
    await addTask('child', parentId: 'root');
    await addTask('earlier', parentId: 'root');
    await addTagAndTime('child', 'child');
    Future<void> deleteAt(String table, String id, int seconds) => a.database.db.customUpdate(
          'UPDATE $table SET deleted_date = ? WHERE id = ?',
          variables: [Variable<DateTime>(DateTime.utc(2026, 5, 1, 12, 0, seconds)), Variable<String>(id)],
        );
    await deleteAt('task_table', 'root', 30);
    await deleteAt('task_table', 'child', 20);
    await deleteAt('task_table', 'earlier', -600);
    await deleteAt('task_tag_table', 'tag-child', 25);
    await deleteAt('task_time_record_table', 'time-child', -600);

    expect((await trashOf(a)).map((entry) => entry.task.id), ['root', 'earlier']);
    expect(await restore(a, 'root'), isTrue);

    expect(await liveIds(a), ['child', 'root', 'tag-child']);
  });

  test('tags and time come back when two devices deleted the task differently', () async {
    await addTask('parent');
    await addTask('subtask', parentId: 'parent');
    await syncDevices(a, b);
    await addTagAndTime('subtask', 'late');
    await delete(a, 'subtask');
    // The later deletion must win the sync, so the two may not share a clock tick.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await delete(b, 'parent');
    await syncDevices(a, b);

    await restore(b, 'parent');
    expect(await liveIds(b), ['parent', 'subtask', 'tag-late', 'time-late']);

    await syncDevices(a, b);
    expect(await liveIds(a), await liveIds(b));
  });

  test('a restored task is shown without a tag that was deleted meanwhile', () async {
    final tags = DriftTagRepository.withDatabase(a.database.db);
    await tags.add(Tag(id: 'gone', createdDate: DateTime.utc(2026), name: 'Gone'));
    await addTask('task');
    await addTagAndTime('task', 'gone');
    await delete(a, 'task');
    await tags.delete((await tags.getById('gone'))!);

    await restore(a, 'task');
    final shown = await GetListTaskTagsQueryHandler(tagRepository: tags, taskTagRepository: tagsOf(a))(
        GetListTaskTagsQuery(taskId: 'task', pageIndex: 0, pageSize: 100));
    final untagged =
        await tasksOf(a).getListWithOptions(pageIndex: 0, pageSize: 100, filter: const TaskQueryFilter(noTags: true));

    expect(shown.items, isEmpty);
    expect(shown.totalItemCount, 0);
    expect(untagged.items.map((task) => task.id), ['task']);
  });

  test('time of a deleted task does not count for its tag', () async {
    await DriftTagRepository.withDatabase(a.database.db)
        .add(Tag(id: 'work', createdDate: DateTime.utc(2026), name: 'Work'));
    await addTask('task');
    await addTagAndTime('task', 'work');
    await tasksOf(a).delete((await tasksOf(a).getById('task'))!);

    expect(await tagsOf(a).getTopTagsByDuration(DateTime.utc(2025), DateTime.utc(2027)), isEmpty);
  });

  test('a restored task with a deleted custom status shows as done or to do', () async {
    await a.database.db.customStatement(
        "INSERT INTO task_status_table (id, created_date, name, deleted_date) VALUES ('gone', 0, 'Gone', 5)");
    await addTask('open', statusId: 'gone');
    await addTask('closed', statusId: 'gone', completedAt: DateTime.utc(2026, 2));
    await addTask('sub', parentId: 'open', statusId: 'gone');

    final shown = {
      for (final task in (await tasksOf(a).getListWithOptions(pageIndex: 0, pageSize: 100)).items)
        task.id: task.statusId,
    };

    expect(shown, {'open': TaskStatusConstants.todoId, 'closed': TaskStatusConstants.doneId});
    final detailed = await tasksOf(a).getListWithDetails(
        pageIndex: 0,
        pageSize: 100,
        filter: TaskQueryFilter(sortBy: [CustomOrder(field: 'status', direction: SortDirection.desc)]));
    expect(detailed.items.map((task) => task.id), ['closed', 'open']);
    expect(detailed.items.last.subTasks.single.statusId, TaskStatusConstants.todoId);
  });
}
