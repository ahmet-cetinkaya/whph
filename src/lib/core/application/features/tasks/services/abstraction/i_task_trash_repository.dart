import 'package:whph/core/application/features/tasks/models/deleted_task_rows.dart';

/// Reads deleted tasks and what was deleted with them.
abstract class ITaskTrashRepository {
  Future<List<DeletedTaskRow>> getDeletedTasks();

  Future<List<DeletedTaskRelation>> getDeletedTagLinks(List<String> taskIds);

  Future<List<DeletedTaskRelation>> getDeletedTimeRecords(List<String> taskIds);
}
