import 'package:acore/acore.dart' hide IRepository;
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/core/application/features/tasks/models/task_deletion.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_events.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_tag_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_time_record_repository.dart';
import 'package:whph/core/application/shared/services/abstraction/i_application_transaction_service.dart';
import 'package:whph/core/application/shared/services/abstraction/i_repository.dart';

class UndoTaskDeletionCommand implements IRequest<UndoTaskDeletionCommandResponse> {
  final TaskDeletion deletion;

  UndoTaskDeletionCommand({required this.deletion});
}

class UndoTaskDeletionCommandResponse {}

/// Brings back what one deletion removed, all of it or nothing. The rows keep
/// their current content; only the deletion is taken back, as a new change that
/// syncs like any other.
class UndoTaskDeletionCommandHandler
    implements IRequestHandler<UndoTaskDeletionCommand, UndoTaskDeletionCommandResponse> {
  final ITaskRepository _taskRepository;
  final ITaskTagRepository _taskTagRepository;
  final ITaskTimeRecordRepository _taskTimeRecordRepository;
  final IApplicationTransactionService _transactions;
  final ITaskEvents? _taskEvents;

  UndoTaskDeletionCommandHandler({
    required ITaskRepository taskRepository,
    required ITaskTagRepository taskTagRepository,
    required ITaskTimeRecordRepository taskTimeRecordRepository,
    required IApplicationTransactionService transactions,
    ITaskEvents? taskEvents,
  })  : _taskRepository = taskRepository,
        _taskTagRepository = taskTagRepository,
        _taskTimeRecordRepository = taskTimeRecordRepository,
        _transactions = transactions,
        _taskEvents = taskEvents;

  @override
  Future<UndoTaskDeletionCommandResponse> call(UndoTaskDeletionCommand request) async {
    final deletion = request.deletion;
    await _transactions.run(() async {
      await _revive(_taskTagRepository, deletion.taskTagIds);
      await _revive(_taskTimeRecordRepository, deletion.timeRecordIds);
      // Subtasks before their parent: a revived parent would otherwise revive
      // them locally without recording it, and other devices would not learn it.
      await _revive(_taskRepository, deletion.taskIds);
    });
    // Lists refresh and future reminders are set again.
    for (final taskId in deletion.taskIds) {
      _taskEvents?.notifyTaskUpdated(taskId);
    }
    return UndoTaskDeletionCommandResponse();
  }

  Future<void> _revive<T extends BaseEntity<String>>(IRepository<T, String> repository, List<String> ids) async {
    for (final id in ids) {
      final item = await repository.getById(id, includeDeleted: true);
      if (item == null) {
        throw BusinessException('Deleted item not found', TaskTranslationKeys.taskNotFoundError);
      }
      if (!item.isDeleted) continue;
      item.deletedDate = null;
      await repository.update(item);
    }
  }
}
