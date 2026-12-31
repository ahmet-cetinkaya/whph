import 'package:acore/acore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/commands/save_task_command.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_task_tags_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_query.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_repository.dart';
import 'package:whph/core/application/features/tasks/services/task_recurrence_service.dart';
import 'package:whph/core/domain/features/tasks/task.dart';

/// FR-008: the next occurrence of a series is never one that was deleted.
void main() {
  final completedAt = DateTime.utc(2030, 1, 1, 9);

  GetTaskQueryResponse dailyTask({DateTime? endDate}) => GetTaskQueryResponse(
        id: 'series',
        createdDate: completedAt,
        title: 'Daily',
        plannedDate: completedAt,
        completedAt: completedAt,
        recurrenceType: RecurrenceType.daily,
        recurrenceEndDate: endDate,
        parentTaskId: null,
        totalDuration: 0,
        subTasksCompletionPercentage: 0,
        subTasks: [],
      );

  Future<List<SaveTaskCommand>> complete(GetTaskQueryResponse task, {required int deletedOccurrences}) async {
    final saved = <SaveTaskCommand>[];
    final service = TaskRecurrenceService(_SilentLogger(), _DeletedOccurrences(deletedOccurrences));
    await service.handleCompletedRecurringTask(task.id, _RecurrenceMediator(task, saved));
    return saved;
  }

  test('a deleted occurrence is skipped', () async {
    final saved = await complete(dailyTask(), deletedOccurrences: 2);

    expect(saved.single.plannedDate, DateTime.utc(2030, 1, 4, 9));
  });

  test('nothing is created when the skipped date was the last of the series', () async {
    final saved = await complete(dailyTask(endDate: DateTime.utc(2030, 1, 2, 23)), deletedOccurrences: 1);

    expect(saved, isEmpty);
  });
}

/// Answers the first [count] occurrence lookups with a deleted task.
class _DeletedOccurrences extends Fake implements ITaskRepository {
  int count;

  _DeletedOccurrences(this.count);

  @override
  Future<Task?> getById(String id, {bool includeDeleted = false}) async {
    if (count == 0 || !includeDeleted) return null;
    count--;
    return Task(id: id, createdDate: DateTime.utc(2030), title: 'Daily', deletedDate: DateTime.utc(2030));
  }
}

class _RecurrenceMediator extends Fake implements Mediator {
  final GetTaskQueryResponse task;
  final List<SaveTaskCommand> saved;

  _RecurrenceMediator(this.task, this.saved);

  @override
  Future<R> send<T extends IRequest<R>, R extends Object?>(T request) async {
    if (request is GetTaskQuery) return task as R;
    if (request is GetListTaskTagsQuery) {
      return GetListTaskTagsQueryResponse(items: [], totalItemCount: 0, pageIndex: 0, pageSize: 10) as R;
    }
    final command = request as SaveTaskCommand;
    saved.add(command);
    return SaveTaskCommandResponse(id: 'next', createdDate: DateTime.utc(2030)) as R;
  }
}

class _SilentLogger extends Fake implements ILogger {
  @override
  void debug(String message, [Object? error, StackTrace? stackTrace, String? component]) {}

  @override
  void info(String message, [Object? error, StackTrace? stackTrace, String? component]) {}

  @override
  void warning(String message, [Object? error, StackTrace? stackTrace, String? component]) {}

  @override
  void error(String message, [Object? error, StackTrace? stackTrace, String? component]) {}
}
