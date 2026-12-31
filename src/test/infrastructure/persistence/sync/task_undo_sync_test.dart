import 'dart:io';

import 'package:acore/acore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/tasks/commands/delete_task_command.dart';
import 'package:whph/core/application/features/tasks/commands/undo_task_deletion_command.dart';
import 'package:whph/core/application/features/tasks/models/task_deletion.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/core/domain/features/tasks/task_tag.dart';
import 'package:whph/core/domain/features/tasks/task_time_record.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_cascade_service.dart';
import 'package:whph/infrastructure/persistence/shared/services/drift_application_transaction_service.dart';

import '../../shared/features/sync/sync_security_test_support.dart';

/// Undo of a task deletion, on the deleting device and on a paired one.
void main() {
  late Directory scratch;
  late SecurityDevice a;
  late SecurityDevice b;
  late DriftTaskRepository tasks;
  late DriftTaskTagRepository tags;
  late DriftTaskTimeRecordRepository records;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('task-undo-');
    a = await SecurityDevice.open('A', scratch);
    b = await SecurityDevice.open('B', scratch);
    await pairDevices(a, b);
    tasks = DriftTaskRepository.withDatabase(a.database.db);
    tags = DriftTaskTagRepository.withDatabase(a.database.db);
    records = DriftTaskTimeRecordRepository.withDatabase(a.database.db);
  });

  tearDown(() async {
    await a.close();
    await b.close();
    await scratch.delete(recursive: true);
  });

  Future<void> addTask(String id, {String? parentId, String? seriesId}) => tasks.add(Task(
        id: id,
        createdDate: DateTime.utc(2026),
        title: id,
        parentTaskId: parentId,
        recurrenceParentId: seriesId,
        plannedDate: DateTime.utc(2030),
      ));

  /// A task with a subtask, a sub-subtask and an occurrence, each tagged and with
  /// logged time, plus a subtask that was deleted on its own before.
  Future<void> seed() async {
    await addTask('root');
    await addTask('child', parentId: 'root');
    await addTask('grandchild', parentId: 'child');
    await addTask('occurrence', seriesId: 'root');
    await addTask('removed-before', parentId: 'root');
    for (final id in ['root', 'child', 'grandchild', 'occurrence']) {
      await tags.add(TaskTag(id: 'tag-$id', createdDate: DateTime.utc(2026), taskId: id, tagId: 'work'));
      await records.add(TaskTimeRecord(id: 'time-$id', createdDate: DateTime.utc(2026), taskId: id, duration: 60));
    }
    await tasks.delete((await tasks.getById('removed-before'))!);
  }

  Future<TaskDeletion> deleteRoot() async {
    final handler = DeleteTaskCommandHandler(
      taskRepository: tasks,
      taskTagRepository: tags,
      taskTimeRecordRepository: records,
      syncCascadeService: DriftSyncCascadeService(a.database.db),
    );
    return (await handler(DeleteTaskCommand(id: 'root'))).deletion;
  }

  Future<void> undo(TaskDeletion deletion) => UndoTaskDeletionCommandHandler(
        taskRepository: tasks,
        taskTagRepository: tags,
        taskTimeRecordRepository: records,
        transactions: DriftApplicationTransactionService(a.database.db),
      )(UndoTaskDeletionCommand(deletion: deletion));

  /// Which rows are live, and their content without the dates of creation and
  /// last change, which SC-001 does not compare.
  Future<List<String>> liveRows(SecurityDevice device) async => [
        for (final table in ['task_table', 'task_tag_table', 'task_time_record_table'])
          for (final row in await device.database.rows('SELECT * FROM $table WHERE deleted_date IS NULL ORDER BY id'))
            '$table ${Map.of(row)
              ..remove('created_date')
              ..remove('modified_date')}',
      ];

  test('undo brings the whole deletion back, here and on the paired device', () async {
    await seed();
    await syncDevices(a, b);
    final before = await liveRows(a);
    expect(await liveRows(b), before);

    final deletion = await deleteRoot();
    await syncDevices(a, b);
    expect(await liveRows(a), isEmpty);
    expect(await liveRows(b), isEmpty);

    await undo(deletion);
    expect(await liveRows(a), before);

    await syncDevices(a, b);
    expect(await liveRows(b), before);
    expect(before.join(), isNot(contains('removed-before')));
  });

  test('the deletion lists subtasks and occurrences before their task', () async {
    await seed();

    final deletion = await deleteRoot();

    expect(deletion.taskIds, ['grandchild', 'child', 'occurrence', 'root']);
    expect(deletion.taskTagIds, hasLength(4));
    expect(deletion.timeRecordIds, hasLength(4));
  });

  test('an undo that cannot bring back everything brings back nothing', () async {
    await seed();
    final deletion = await deleteRoot();
    deletion.taskIds.add('no-such-task');

    await expectLater(undo(deletion), throwsA(isA<BusinessException>()));

    expect(await liveRows(a), isEmpty);
  });

  test('a second undo changes nothing', () async {
    await seed();
    final deletion = await deleteRoot();
    await undo(deletion);
    final restored = await liveRows(a);

    await undo(deletion);

    expect(await liveRows(a), restored);
  });
}
