import 'package:acore/acore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/habits/commands/save_habit_command.dart';
import 'package:whph/core/application/features/tasks/commands/save_task_command.dart';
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

  test('a device on the old sync gets the new task from a repair, not the renumbered order', () async {
    await seedFullList('old');
    // Stored times have whole seconds, and the last sync has to lie after the seeded tasks.
    await Future<void>.delayed(const Duration(seconds: 2));
    final lastSync = DateTime.now().toUtc().subtract(const Duration(seconds: 1));

    await saveTask(SaveTaskCommand(title: 'new'));

    final sent = (await tasks.getPaginatedSyncData(lastSync)).data;
    expect(sent.createSync.map((task) => task.title), ['new']);
    expect(sent.updateSync, isEmpty);
    // That device still holds the old ranks, and no rank within the limit sorts behind the last of them.
    final ranksThere = fullListRanks();
    final sortingBeforeNew = ranksThere.where((rank) => rank.compareTo(sent.createSync.single.order) < 0).length;
    expect(sortingBeforeNew, lessThan(ranksThere.length ~/ 2), reason: 'the new task shows near the start there');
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
