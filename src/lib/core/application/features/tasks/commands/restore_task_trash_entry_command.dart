import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/commands/undo_task_deletion_command.dart';
import 'package:whph/core/application/features/tasks/models/deleted_task_rows.dart';
import 'package:whph/core/application/features/tasks/models/task_deletion.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_trash_repository.dart';
import 'package:whph/core/application/features/tasks/services/task_trash_grouping.dart';

class RestoreTaskTrashEntryCommand implements IRequest<RestoreTaskTrashEntryCommandResponse> {
  final String taskId;

  RestoreTaskTrashEntryCommand({required this.taskId});
}

class RestoreTaskTrashEntryCommandResponse {
  /// The user must hear that such a restore may not be exact (FR-018).
  final bool wasOldDeletion;

  RestoreTaskTrashEntryCommandResponse({this.wasOldDeletion = false});
}

class RestoreTaskTrashEntryCommandHandler
    implements IRequestHandler<RestoreTaskTrashEntryCommand, RestoreTaskTrashEntryCommandResponse> {
  final ITaskTrashRepository _trashRepository;
  final UndoTaskDeletionCommandHandler _undoHandler;

  RestoreTaskTrashEntryCommandHandler({
    required ITaskTrashRepository trashRepository,
    required UndoTaskDeletionCommandHandler undoHandler,
  })  : _trashRepository = trashRepository,
        _undoHandler = undoHandler;

  @override
  Future<RestoreTaskTrashEntryCommandResponse> call(RestoreTaskTrashEntryCommand request) async {
    // Read again: a sync may have changed the entry since the list was shown.
    final entries = groupDeletedTasks(await _trashRepository.getDeletedTasks());
    final entry = entries.where((e) => e.task.id == request.taskId).firstOrNull;
    // Already restored elsewhere: nothing left to change.
    if (entry == null) return RestoreTaskTrashEntryCommandResponse();

    final members = {for (final member in entry.members) member.id: member};
    final taskIds = members.keys.toList();
    final deletion = TaskDeletion(title: entry.task.title)
      ..taskIds.addAll(taskIds)
      ..taskTagIds.addAll(_deletedWith(await _trashRepository.getDeletedTagLinks(taskIds), members))
      ..timeRecordIds.addAll(_deletedWith(await _trashRepository.getDeletedTimeRecords(taskIds), members));
    await _undoHandler(UndoTaskDeletionCommand(deletion: deletion));
    return RestoreTaskTrashEntryCommandResponse(wasOldDeletion: entry.task.isOld);
  }

  /// The relations that went with a task, not those removed on their own or with their tag (PB-5). A recorded cause
  /// need not be the task's: another device may have deleted the task again, with its parent.
  Iterable<String> _deletedWith(List<DeletedTaskRelation> relations, Map<String, DeletedTaskRow> members) =>
      relations.where((relation) {
        final task = members[relation.taskId]!;
        if (task.isOld) return relation.isOld && isWithinOldDeletionWindow(relation.deletedAt, task.deletedAt);
        return relation.causeTaskId != null;
      }).map((relation) => relation.id);
}
