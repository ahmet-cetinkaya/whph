import 'package:acore/acore.dart' hide IRepository;
import 'package:whph/core/application/features/habits/services/i_habit_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_repository.dart';
import 'package:whph/core/application/shared/utils/order_append.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/tasks/task.dart';

/// Gives new ranks to the task and habit lists that have no room behind their last item.
///
/// Runs at app start and not only on the next add: a repaired position is not sent to other devices, so each
/// device has to arrive at the same ranks by itself, before new items reach it from elsewhere.
Future<void> repairFullLists(ITaskRepository tasks, IHabitRepository habits) async {
  final withoutRoom = CustomWhereFilter('deleted_date IS NULL AND `order` >= ?', [firstRankWithoutRoom]);

  final parentTaskIds = (await tasks.getAll(customWhereFilter: withoutRoom)).map((task) => task.parentTaskId).toSet();
  for (final parentTaskId in parentTaskIds) {
    await renumberList<Task>(tasks,
        siblings: siblingTasks(parentTaskId),
        orderOf: (task) => task.order,
        setOrder: (task, order) => task.order = order);
  }

  if ((await habits.getAll(customWhereFilter: withoutRoom)).isEmpty) return;
  await renumberList<Habit>(
    habits,
    siblings: CustomWhereFilter('deleted_date IS NULL', const []),
    orderOf: (habit) => habit.order,
    setOrder: (habit, order) => habit.order = order,
  );
}

/// The list a task under [parentTaskId] belongs to.
CustomWhereFilter siblingTasks(String? parentTaskId) => CustomWhereFilter(
      "parent_task_id ${parentTaskId != null ? '= ?' : 'IS NULL'} AND deleted_date IS NULL",
      parentTaskId != null ? [parentTaskId] : [],
    );
