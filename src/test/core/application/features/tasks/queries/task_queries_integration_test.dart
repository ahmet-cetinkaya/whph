import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:whph/core/application/features/tasks/queries/get_task_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_tasks_query.dart';
import 'package:whph/core/application/features/tasks/commands/update_task_order_command.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_status_repository.dart';
import 'package:whph/core/application/features/tasks/models/task_sort_fields.dart';

import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/core/domain/features/tasks/task_status_constants.dart';
import 'package:acore/acore.dart';

void main() {
  group('Task Queries Integration Tests', () {
    late AppDatabase database;
    late DriftTaskRepository taskRepository;
    late DriftTaskTimeRecordRepository taskTimeRecordRepository;
    late DriftTaskStatusRepository taskStatusRepository;
    late GetTaskQueryHandler getTaskHandler;
    late GetListTasksQueryHandler getListTasksHandler;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    });

    setUp(() async {
      database = AppDatabase.forTesting();
      taskRepository = DriftTaskRepository.withDatabase(database);
      taskTimeRecordRepository = DriftTaskTimeRecordRepository.withDatabase(database);
      taskStatusRepository = DriftTaskStatusRepository.withDatabase(database);

      // Initialize the query handlers with the repositories
      getTaskHandler = GetTaskQueryHandler(
        taskRepository: taskRepository,
        taskTimeRecordRepository: taskTimeRecordRepository,
      );

      getListTasksHandler = GetListTasksQueryHandler(
        taskRepository: taskRepository,
        taskStatusRepository: taskStatusRepository,
      );
    });

    tearDown(() async {
      await database.close();
    });

    /// `add` stamps created_date with the current time, kept at whole-second
    /// precision, so tasks added across a second boundary lose the dates the
    /// tests set and reorder their tie-breaks. Writing the intended date back
    /// keeps the created_date tie-breaker deterministic.
    Future<void> addTask(Task task) async {
      final createdDate = task.createdDate;
      await taskRepository.add(task);
      await (database.update(database.taskTable)..where((t) => t.id.equals(task.id)))
          .write(TaskTableCompanion(createdDate: Value(createdDate)));
    }

    group('GetTaskQuery Integration Tests', () {
      test('should retrieve a task from the database', () async {
        // Arrange - Create and store a task
        final task = Task(
          id: 'integration-test-1',
          createdDate: DateTime.utc(2024, 1, 1),
          title: 'Integration Test Task',
          description: 'Task for integration testing',
          priority: EisenhowerPriority.urgentImportant,
          plannedDate: DateTime.utc(2024, 1, 15),
          deadlineDate: DateTime.utc(2024, 1, 20),
          estimatedTime: 3600,
          parentTaskId: null,
        );

        await addTask(task);

        // Act - Execute the query
        final query = GetTaskQuery(id: 'integration-test-1');
        final result = await getTaskHandler(query);

        // Assert - Verify the result
        expect(result.id, task.id);
        expect(result.title, task.title);
        expect(result.description, task.description);
        expect(result.priority, task.priority);
        expect(result.plannedDate, task.plannedDate);
        expect(result.deadlineDate, task.deadlineDate);
        expect(result.estimatedTime, task.estimatedTime);
      });

      test('should throw BusinessException when task does not exist', () async {
        // Act & Assert - Execute the query for a non-existent task
        final query = GetTaskQuery(id: 'non-existent-task');
        expect(
          () => getTaskHandler(query),
          throwsA(isA<BusinessException>()),
        );
      });
    });

    group('GetListTasksQuery Integration Tests', () {
      test('should retrieve paginated list of tasks', () async {
        // Arrange - Create and store multiple tasks
        final tasks = [
          Task(
            id: 'list-test-1',
            createdDate: DateTime.utc(2024, 1, 1),
            title: 'First Task',
            parentTaskId: null,
          ),
          Task(
            id: 'list-test-2',
            createdDate: DateTime.utc(2024, 1, 2),
            title: 'Second Task',
            parentTaskId: null,
          ),
          Task(
            id: 'list-test-3',
            createdDate: DateTime.utc(2024, 1, 3),
            title: 'Third Task',
            parentTaskId: null,
          ),
        ];

        for (final task in tasks) {
          await addTask(task);
        }

        // Act - Execute the query
        final query = GetListTasksQuery(pageIndex: 0, pageSize: 10);
        final result = await getListTasksHandler(query);

        // Assert - Verify the results
        expect(result.items.length, greaterThanOrEqualTo(3));
        expect(result.totalItemCount, greaterThanOrEqualTo(3));
        expect(result.pageIndex, 0);
        expect(result.pageSize, 10);

        // Check that our created tasks are in the results
        final resultIds = result.items.map((item) => item.id).toList();
        expect(resultIds, contains('list-test-1'));
        expect(resultIds, contains('list-test-2'));
        expect(resultIds, contains('list-test-3'));
      });

      test('should handle empty database', () async {
        // Act - Execute the query with no tasks in database
        final query = GetListTasksQuery(pageIndex: 0, pageSize: 10);
        final result = await getListTasksHandler(query);

        // Assert - Verify empty results
        expect(result.items, isEmpty);
        expect(result.totalItemCount, 0);
        expect(result.pageIndex, 0);
        expect(result.pageSize, 10);
      });

      test('should apply filters correctly', () async {
        // Arrange - Create and store tasks with different properties
        final tasks = [
          Task(
            id: 'filter-test-1',
            createdDate: DateTime.utc(2024, 1, 1),
            title: 'Completed Task',
            completedAt: DateTime.utc(2024, 1, 2),
            parentTaskId: null,
          ),
          Task(
            id: 'filter-test-2',
            createdDate: DateTime.utc(2024, 1, 1),
            title: 'Incomplete Task',
            completedAt: null,
            parentTaskId: null,
          ),
        ];

        for (final task in tasks) {
          await addTask(task);
        }

        // Act - Execute the query with filter for completed tasks only
        final query = GetListTasksQuery(
          pageIndex: 0,
          pageSize: 10,
          filterByCompleted: true, // Only completed tasks
        );
        final result = await getListTasksHandler(query);

        // Assert - Verify filtered results
        expect(result.items.length, 1);
        expect(result.items[0].id, 'filter-test-1');
        expect(result.items[0].isCompleted, true);
        expect(result.totalItemCount, 1);
      });

      test('should handle pagination correctly', () async {
        // Arrange - Create more tasks than the page size
        final tasks = List.generate(15, (index) {
          return Task(
            id: 'pagination-test-$index',
            createdDate: DateTime.utc(2024, 1, 1).add(Duration(days: index)),
            title: 'Pagination Task $index',
            parentTaskId: null,
          );
        });

        for (final task in tasks) {
          await addTask(task);
        }

        // Act - Get first page
        final firstPageQuery = GetListTasksQuery(pageIndex: 0, pageSize: 5);
        final firstPageResult = await getListTasksHandler(firstPageQuery);

        // Act - Get second page
        final secondPageQuery = GetListTasksQuery(pageIndex: 1, pageSize: 5);
        final secondPageResult = await getListTasksHandler(secondPageQuery);

        // Assert - Verify pagination results
        expect(firstPageResult.items.length, 5);
        expect(firstPageResult.totalItemCount, 15);
        expect(firstPageResult.pageIndex, 0);
        expect(firstPageResult.pageSize, 5);

        expect(secondPageResult.items.length, 5);
        expect(secondPageResult.totalItemCount, 15);
        expect(secondPageResult.pageIndex, 1);
        expect(secondPageResult.pageSize, 5);

        // Ensure no overlap between pages
        final firstPageIds = firstPageResult.items.map((item) => item.id).toSet();
        final secondPageIds = secondPageResult.items.map((item) => item.id).toSet();
        expect(firstPageIds.intersection(secondPageIds), isEmpty);
      });
      test('should sort tasks locally by title case-insensitively', () async {
        final task1 = Task(
            id: '1',
            title: 'Apple',
            createdDate: DateTime.now(),
            modifiedDate: DateTime.now(),
            deletedDate: null,
            completedAt: null,
            priority: EisenhowerPriority.urgentImportant,
            order: 'U');
        final task2 = Task(
            id: '2',
            title: 'Banana',
            createdDate: DateTime.now(),
            modifiedDate: DateTime.now(),
            deletedDate: null,
            completedAt: null,
            priority: EisenhowerPriority.urgentImportant,
            order: 'U');
        final task3 = Task(
            id: '3',
            title: 'apple 2',
            createdDate: DateTime.now(),
            modifiedDate: DateTime.now(),
            deletedDate: null,
            completedAt: null,
            priority: EisenhowerPriority.urgentImportant,
            order: 'U');
        final task4 = Task(
            id: '4',
            title: 'card',
            createdDate: DateTime.now(),
            modifiedDate: DateTime.now(),
            deletedDate: null,
            completedAt: null,
            priority: EisenhowerPriority.urgentImportant,
            order: 'U');

        await addTask(task1);
        await addTask(task2);
        await addTask(task3);
        await addTask(task4);

        final query = GetListTasksQuery(
            pageIndex: 0,
            pageSize: 10,
            sortBy: [SortOption(field: TaskSortFields.title, direction: SortDirection.asc)],
            sortByCustomSort: false);

        final result = await getListTasksHandler.call(query);

        expect(result.items.length, 4);
        expect(result.items[0].title, 'Apple');
        expect(result.items[1].title, 'apple 2');
        expect(result.items[2].title, 'Banana');
        expect(result.items[3].title, 'card');
      });

      test('orders custom-sorted tasks by rank, creation date, and id across repeated queries', () async {
        // Given
        final createdDate = DateTime.utc(2024, 1, 1);
        final tasks = [
          Task(id: 'custom-c', title: 'A', createdDate: createdDate, parentTaskId: null, order: 'V'),
          Task(id: 'custom-b', title: 'B', createdDate: createdDate, parentTaskId: null, order: 'U'),
          Task(id: 'custom-a', title: 'C', createdDate: createdDate, parentTaskId: null, order: 'U'),
        ];
        for (final task in tasks) {
          await addTask(task);
        }
        final query = GetListTasksQuery(
          pageIndex: 0,
          pageSize: 10,
          sortBy: [SortOption(field: TaskSortFields.title, direction: SortDirection.asc)],
          sortByCustomSort: true,
          enableGrouping: true,
        );

        // When
        final results = await Future.wait(List.generate(5, (_) => getListTasksHandler(query)));

        // Then
        for (final result in results) {
          expect(result.items.map((task) => task.id), ['custom-a', 'custom-b', 'custom-c']);
        }
      });

      test('keeps status grouping ahead of custom task ordering', () async {
        // Given
        final tasks = [
          Task(
              id: 'todo-later',
              title: 'Todo later',
              createdDate: DateTime.utc(2024, 1, 2),
              parentTaskId: null,
              statusId: 'todo',
              order: 'V'),
          Task(
              id: 'done-first',
              title: 'Done first',
              createdDate: DateTime.utc(2024, 1, 1),
              parentTaskId: null,
              statusId: 'done',
              order: 'U'),
          Task(
              id: 'todo-first',
              title: 'Todo first',
              createdDate: DateTime.utc(2024, 1, 1),
              parentTaskId: null,
              statusId: 'todo',
              order: 'U'),
        ];
        for (final task in tasks) {
          await addTask(task);
        }

        // When
        final result = await getListTasksHandler(GetListTasksQuery(
          pageIndex: 0,
          pageSize: 10,
          enableGrouping: true,
          groupBy: SortOption(field: TaskSortFields.status, direction: SortDirection.asc),
          sortByCustomSort: true,
        ));

        // Then
        expect(result.items.map((task) => task.id), ['done-first', 'todo-first', 'todo-later']);
      });

      test('custom sort e2e reorders tasks through commands and queries', () async {
        final tasks = [
          Task(
              id: 'task-1',
              title: 'Echo',
              createdDate: DateTime.utc(2024, 1, 1),
              parentTaskId: null,
              statusId: TaskStatusConstants.todoId,
              order: 'U'),
          Task(
              id: 'task-2',
              title: 'Delta',
              createdDate: DateTime.utc(2024, 1, 2),
              parentTaskId: null,
              statusId: TaskStatusConstants.doneId,
              order: 'V'),
          Task(
              id: 'task-3',
              title: 'Charlie',
              createdDate: DateTime.utc(2024, 1, 3),
              parentTaskId: null,
              statusId: TaskStatusConstants.todoId,
              order: 'W'),
          Task(
              id: 'task-4',
              title: 'Bravo',
              createdDate: DateTime.utc(2024, 1, 4),
              parentTaskId: null,
              statusId: TaskStatusConstants.doneId,
              order: 'X'),
          Task(
              id: 'task-5',
              title: 'Alpha',
              createdDate: DateTime.utc(2024, 1, 5),
              parentTaskId: null,
              statusId: TaskStatusConstants.todoId,
              order: 'Y'),
        ];
        for (final task in tasks) {
          await addTask(task);
        }
        final updateOrder = UpdateTaskOrderCommandHandler(taskRepository);

        Future<void> expectCustomOrder(List<String> expectedIds) async {
          final result = await getListTasksHandler(GetListTasksQuery(
            pageIndex: 0,
            pageSize: 10,
            filterByParentTaskId: null,
            sortByCustomSort: true,
            groupBy: null,
          ));
          expect(result.items.map((task) => task.id).toList(), expectedIds);
        }

        await updateOrder(UpdateTaskOrderCommand(
          taskId: 'task-5',
          targetIndex: 0,
        ));
        await expectCustomOrder(['task-5', 'task-1', 'task-2', 'task-3', 'task-4']);

        await updateOrder(UpdateTaskOrderCommand(
          taskId: 'task-1',
          targetIndex: 2,
        ));
        await expectCustomOrder(['task-5', 'task-2', 'task-1', 'task-3', 'task-4']);

        await updateOrder(UpdateTaskOrderCommand(
          taskId: 'task-5',
          targetIndex: 4,
        ));
        await expectCustomOrder(['task-2', 'task-1', 'task-3', 'task-4', 'task-5']);

        final groupedResult = await getListTasksHandler(GetListTasksQuery(
          pageIndex: 0,
          pageSize: 10,
          sortByCustomSort: true,
          enableGrouping: true,
          groupBy: SortOption(field: TaskSortFields.status, direction: SortDirection.asc),
        ));
        expect(groupedResult.items.map((task) => task.id).toList(), ['task-1', 'task-3', 'task-5', 'task-2', 'task-4']);

        final nonCustomResult = await getListTasksHandler(GetListTasksQuery(
          pageIndex: 0,
          pageSize: 10,
          sortByCustomSort: false,
          enableGrouping: false,
          sortBy: [SortOption(field: TaskSortFields.title, direction: SortDirection.asc)],
        ));
        expect(
            nonCustomResult.items.map((task) => task.id).toList(), ['task-5', 'task-4', 'task-3', 'task-2', 'task-1']);
      });

      test('reorder handler trusts SQL ORDER BY on mixed-case ranks without a redundant Dart re-sort', () async {
        // OrderRank's base-62 alphabet is 0-9A-Za-z: digits, then uppercase,
        // then lowercase. SQLite's default BINARY collation sorts by byte
        // value, which happens to place '9' < 'A' < 'Z' < 'a' < 'z' — the
        // same order OrderRank relies on. If a COLLATE NOCASE crept into the
        // sibling query, uppercase and lowercase ranks would compare equal
        // and this exact case-mixed sequence would come back scrambled.
        final tasks = [
          Task(id: 'digit', title: 'digit', createdDate: DateTime.utc(2024, 1, 1), order: '5'),
          Task(id: 'upper', title: 'upper', createdDate: DateTime.utc(2024, 1, 2), order: 'M'),
          Task(id: 'lower', title: 'lower', createdDate: DateTime.utc(2024, 1, 3), order: 'm'),
        ];
        for (final task in tasks) {
          await addTask(task);
        }
        final updateOrder = UpdateTaskOrderCommandHandler(taskRepository);

        // Move 'lower' to land strictly between 'digit' and 'upper' —
        // beforeTaskId is the neighbor that ends up immediately before the
        // moved item, afterTaskId the one immediately after. This only
        // produces the expected rank if the handler's sibling list is
        // already correctly ordered straight from SQL.
        await updateOrder(UpdateTaskOrderCommand(
          taskId: 'lower',
          targetIndex: 1,
          beforeTaskId: 'digit',
          afterTaskId: 'upper',
        ));

        final result = await getListTasksHandler(GetListTasksQuery(
          pageIndex: 0,
          pageSize: 10,
          filterByParentTaskId: null,
          sortByCustomSort: true,
          groupBy: null,
        ));
        expect(result.items.map((task) => task.id).toList(), ['digit', 'lower', 'upper']);
      });
    });
  });
}
