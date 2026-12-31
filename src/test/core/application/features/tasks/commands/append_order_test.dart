import 'package:acore/acore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/habits/commands/save_habit_command.dart';
import 'package:whph/core/application/features/tasks/commands/save_task_command.dart';
import 'package:whph/core/application/shared/utils/list_rank_repair.dart';
import 'package:whph/core/application/shared/utils/order_append.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/features/settings/repositories/drift_settings_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';

/// Adding items must never fail because the rank space behind the last one is used up.
void main() {
  late AppDatabase database;
  late DriftTaskRepository tasks;
  late SaveTaskCommandHandler saveTask;

  setUp(() {
    database = AppDatabase.forTesting();
    AppDatabase.setInstanceForTesting(database);
    tasks = DriftTaskRepository.withDatabase(database);
    saveTask = SaveTaskCommandHandler(
      taskService: tasks,
      taskTagRepository: DriftTaskTagRepository.withDatabase(database),
      taskTimeRecordRepository: DriftTaskTimeRecordRepository.withDatabase(database),
      settingRepository: DriftSettingRepository.withDatabase(database),
    );
  });

  tearDown(() async {
    await database.close();
    AppDatabase.resetInstance();
  });

  /// The ranks a list got from appending until nothing fitted behind the last item any more.
  List<String> fullListRanks() {
    final ranks = [OrderRank.initialRank];
    while (!OrderRank.cannotFit(beforeOrder: ranks.last)) {
      ranks.add(OrderRank.neighborRank(beforeOrder: ranks.last));
    }
    return ranks;
  }

  Future<void> seedFullList(String prefix, {String? parentTaskId}) async {
    for (final (index, rank) in fullListRanks().indexed) {
      await tasks.add(Task(
        id: '$prefix$index',
        createdDate: DateTime.utc(2026),
        title: '$prefix$index',
        order: rank,
        parentTaskId: parentTaskId,
      ));
    }
  }

  Future<List<Task>> listInOrder(String? parentTaskId) async {
    final all = await tasks.getAll();
    return all.where((task) => task.parentTaskId == parentTaskId).toList()..sort((a, b) => a.order.compareTo(b.order));
  }

  Future<List<String>> titlesInOrder(String? parentTaskId) async =>
      (await listInOrder(parentTaskId)).map((task) => task.title).toList();

  test('1000 tasks in a row are all created, in the order they were added', () async {
    for (var i = 0; i < 1000; i++) {
      await saveTask(SaveTaskCommand(title: 'task $i'));
    }

    expect(await titlesInOrder(null), [for (var i = 0; i < 1000; i++) 'task $i']);
    expect(OrderRank.needsNormalization([for (final task in await listInOrder(null)) task.order]), isFalse);
    expect((await listInOrder(null)).every((task) => task.modifiedDate == null), isTrue,
        reason: 'no existing task was rewritten');
  });

  test('a full list takes a new task at its end and keeps its visible order', () async {
    await seedFullList('old');
    final before = await titlesInOrder(null);

    await saveTask(SaveTaskCommand(title: 'new'));

    expect(await titlesInOrder(null), [...before, 'new']);
    expect((await listInOrder(null)).every((task) => task.modifiedDate == null), isTrue,
        reason: 'a repair is not an edit, so it cannot override one made on another device');
    expect(OrderRank.needsNormalization([for (final task in await listInOrder(null)) task.order]), isFalse);
  });

  test('the repair at start renumbers full lists only, without editing anything', () async {
    await tasks.add(Task(id: 'parent', createdDate: DateTime.utc(2026), title: 'parent', order: 'U'));
    await seedFullList('sub', parentTaskId: 'parent');
    final before = await titlesInOrder('parent');

    await repairFullLists(tasks, DriftHabitRepository.withDatabase(database));

    expect(await titlesInOrder('parent'), before);
    final subtasks = await listInOrder('parent');
    expect(rankAfter(subtasks.last.order), isNotNull);
    expect(subtasks.every((task) => task.modifiedDate == null), isTrue);
    expect((await tasks.getById('parent'))!.order, 'U');
  });

  /// What a device holds after the repair: the ranks by id, in the visible order.
  Future<Map<String, String>> repairedRanks(Iterable<(String, String)> idsAndRanks) async {
    await tasks.truncate();
    for (final (id, rank) in idsAndRanks) {
      await tasks.add(Task(id: id, createdDate: DateTime.utc(2026), title: id, order: rank));
    }
    await repairFullLists(tasks, DriftHabitRepository.withDatabase(database));
    return {for (final task in await listInOrder(null)) task.id: task.order};
  }

  test('devices holding different items give every shared item the same rank', () async {
    final all = [for (final (index, rank) in fullListRanks().indexed) ('old$index', rank)];

    final here = await repairedRanks(all);
    // The other device misses some items the first one has: deleted there, or not synced yet.
    final there = await repairedRanks([
      for (final (index, item) in all.indexed)
        if (index % 3 != 0) item
    ]);

    expect(there, {for (final id in there.keys) id: here[id]});
    final newRankHere = rankAfter(here.values.last)!;
    expect(there.values.every((rank) => rank.compareTo(newRankHere) < 0), isTrue);
  });

  test('devices whose ranks differ each keep their own order', () async {
    final ranks = fullListRanks();
    final ids = [for (var i = 0; i < ranks.length; i++) 'old$i'];

    final here = await repairedRanks([for (var i = 0; i < ids.length; i++) (ids[i], ranks[i])]);
    final there = await repairedRanks([for (var i = 0; i < ids.length; i++) (ids[ids.length - 1 - i], ranks[i])]);

    expect(here.keys, ids);
    expect(there.keys, ids.reversed);
  });

  test('a full subtask list is repaired without touching any other list', () async {
    await tasks.add(Task(id: 'parent', createdDate: DateTime.utc(2026), title: 'parent', order: 'U'));
    await seedFullList('sub', parentTaskId: 'parent');
    final before = await titlesInOrder('parent');

    await saveTask(SaveTaskCommand(title: 'new', parentTaskId: 'parent'));

    expect(await titlesInOrder('parent'), [...before, 'new']);
    final parent = (await tasks.getById('parent'))!;
    expect((parent.order, parent.modifiedDate), ('U', null));
  });

  test('a full habit list takes a new habit at its end and keeps its visible order', () async {
    final habits = DriftHabitRepository.withDatabase(database);
    for (final (index, rank) in fullListRanks().indexed) {
      await habits.add(
          Habit(id: 'old$index', createdDate: DateTime.utc(2026), name: 'old$index', description: '', order: rank));
    }
    Future<List<String>> names() async =>
        ((await habits.getAll())..sort((a, b) => a.order.compareTo(b.order))).map((habit) => habit.name).toList();
    final before = await names();

    await SaveHabitCommandHandler(habitRepository: habits)(SaveHabitCommand(name: 'new', description: ''));

    expect(await names(), [...before, 'new']);
  });
}
