import 'package:drift/drift.dart';
import 'package:whph/core/application/features/tasks/models/deleted_task_rows.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_trash_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_table_policy.dart';

/// Reads deleted rows with the cause the sync capture recorded on their tombstone.
class DriftTaskTrashRepository implements ITaskTrashRepository {
  final AppDatabase _database;

  DriftTaskTrashRepository() : _database = AppDatabase.instance();

  DriftTaskTrashRepository.withDatabase(this._database);

  @override
  Future<List<DeletedTaskRow>> getDeletedTasks() async {
    final rows = await _database.customSelect('''
      SELECT x.id, x.title, x.deleted_date, x.parent_task_id, x.recurrence_parent_id,
             cause.pk AS cause_task_id, clock.cause_row_id
      FROM task_table x ${_causeJoins('task_table')}
      WHERE x.deleted_date IS NOT NULL
      ''').get();
    return [
      for (final row in rows)
        DeletedTaskRow(
          id: row.read<String>('id'),
          title: row.read<String>('title'),
          deletedAt: row.read<DateTime>('deleted_date'),
          parentTaskId: row.readNullable<String>('parent_task_id'),
          recurrenceParentId: row.readNullable<String>('recurrence_parent_id'),
          causeTaskId: row.readNullable<String>('cause_task_id'),
          isOld: row.data['cause_row_id'] == null,
        ),
    ];
  }

  @override
  Future<List<DeletedTaskRelation>> getDeletedTagLinks(List<String> taskIds) =>
      _getDeletedRelations('task_tag_table', taskIds);

  @override
  Future<List<DeletedTaskRelation>> getDeletedTimeRecords(List<String> taskIds) =>
      _getDeletedRelations('task_time_record_table', taskIds);

  Future<List<DeletedTaskRelation>> _getDeletedRelations(String table, List<String> taskIds) async {
    if (taskIds.isEmpty) return [];
    final rows = await _database.customSelect(
      '''
      SELECT x.id, x.task_id, x.deleted_date, cause.pk AS cause_task_id, clock.cause_row_id
      FROM $table x ${_causeJoins(table)}
      WHERE x.deleted_date IS NOT NULL AND x.task_id IN (${List.filled(taskIds.length, '?').join(',')})
      ''',
      variables: [for (final id in taskIds) Variable<String>(id)],
    ).get();
    return [
      for (final row in rows)
        DeletedTaskRelation(
          id: row.read<String>('id'),
          taskId: row.read<String>('task_id'),
          deletedAt: row.read<DateTime>('deleted_date'),
          causeTaskId: row.readNullable<String>('cause_task_id'),
          isOld: row.data['cause_row_id'] == null,
        ),
    ];
  }

  /// Joins the tombstone of row `x` of [table] and, when its cause is a task, that task's sync row.
  String _causeJoins(String table) => '''
      LEFT JOIN sync_row ON sync_row.tbl_id = ${_tableId(table)} AND sync_row.pk = x.id
      LEFT JOIN sync_clock clock ON clock.key = sync_row.id * $packedKeyFactor + $tombstoneColId
      LEFT JOIN sync_row cause ON cause.id = clock.cause_row_id AND cause.tbl_id = ${_tableId('task_table')}''';

  int _tableId(String table) => syncTablePolicies.firstWhere((policy) => policy.tableName == table).tblId;
}
