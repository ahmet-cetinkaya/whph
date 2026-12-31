import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_cascade_service.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_tag_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_time_record_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_events.dart';
import 'package:acore/acore.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/core/application/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/core/application/features/tasks/models/task_deletion.dart';

class DeleteTaskCommand implements IRequest<DeleteTaskCommandResponse> {
  final String id;

  DeleteTaskCommand({required this.id});
}

class DeleteTaskCommandResponse {
  final TaskDeletion deletion;

  DeleteTaskCommandResponse({required this.deletion});
}

class DeleteTaskCommandHandler implements IRequestHandler<DeleteTaskCommand, DeleteTaskCommandResponse> {
  final ITaskRepository _taskRepository;
  final ITaskTagRepository _taskTagRepository;
  final ITaskTimeRecordRepository _taskTimeRecordRepository;
  final ITaskEvents? _taskEvents;
  final ISyncCascadeService _syncCascadeService;

  DeleteTaskCommandHandler({
    required ITaskRepository taskRepository,
    required ITaskTagRepository taskTagRepository,
    required ITaskTimeRecordRepository taskTimeRecordRepository,
    ITaskEvents? taskEvents,
    required ISyncCascadeService syncCascadeService,
  })  : _taskRepository = taskRepository,
        _taskTagRepository = taskTagRepository,
        _taskTimeRecordRepository = taskTimeRecordRepository,
        _taskEvents = taskEvents,
        _syncCascadeService = syncCascadeService;

  @override
  Future<DeleteTaskCommandResponse> call(DeleteTaskCommand request) async {
    Task? task = await _taskRepository.getById(request.id);
    if (task == null) {
      throw BusinessException('Task not found', TaskTranslationKeys.taskNotFoundError);
    }

    // Cascade delete: Delete all related entities first, stamped with the
    // root task as their tombstone cause (D5b).
    final deletion = TaskDeletion(title: task.title);
    await _syncCascadeService.withCause('task_table', task.id, () async {
      await _deleteRelatedEntities(request.id, deletion);
      await _taskRepository.delete(task);
      deletion.taskIds.add(task.id);
    });
    // Every removed task, not only the root: each may have a reminder to cancel.
    for (final taskId in deletion.taskIds) {
      _taskEvents?.notifyTaskDeleted(taskId);
    }

    return DeleteTaskCommandResponse(deletion: deletion);
  }

  /// Deletes all entities related to the task
  Future<void> _deleteRelatedEntities(String taskId, TaskDeletion deletion) async {
    // Delete task tags
    final taskTags = await _taskTagRepository.getByTaskId(taskId);
    for (final taskTag in taskTags) {
      await _taskTagRepository.delete(taskTag);
      deletion.taskTagIds.add(taskTag.id);
    }

    // Delete task time records
    final taskTimeRecords = await _taskTimeRecordRepository.getByTaskId(taskId);
    for (final taskTimeRecord in taskTimeRecords) {
      await _taskTimeRecordRepository.delete(taskTimeRecord);
      deletion.timeRecordIds.add(taskTimeRecord.id);
    }

    // Delete child tasks (subtasks)
    final childTasks = await _taskRepository.getByParentTaskId(taskId);
    for (final childTask in childTasks) {
      // Recursively delete child tasks and their related entities
      await _deleteRelatedEntities(childTask.id, deletion);
      await _taskRepository.delete(childTask);
      deletion.taskIds.add(childTask.id);
    }

    // Delete recurring task instances
    final recurringInstances = await _taskRepository.getByRecurrenceParentId(taskId);
    for (final recurringInstance in recurringInstances) {
      // Recursively delete recurring instances and their related entities
      await _deleteRelatedEntities(recurringInstance.id, deletion);
      await _taskRepository.delete(recurringInstance);
      deletion.taskIds.add(recurringInstance.id);
    }
  }
}
