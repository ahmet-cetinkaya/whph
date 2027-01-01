// A sync writes rows and reports progress; it calls no TasksService or HabitsService notification.
// These tests change the database the way a sync does and check what happens to the alarms.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:whph/core/application/features/habits/queries/get_habit_query.dart';
import 'package:whph/core/application/features/habits/queries/get_list_habit_records_query.dart';
import 'package:whph/core/application/features/habits/queries/get_list_habits_query.dart';
import 'package:whph/core/application/features/sync/services/sync_progress_tracker.dart';
import 'package:whph/core/application/features/tasks/models/task_list_item.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_tasks_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_query.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/habits/habit_record_status.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/presentation/ui/features/habits/services/habits_service.dart';
import 'package:whph/presentation/ui/features/notifications/services/reminder_service.dart';
import 'package:whph/presentation/ui/features/tasks/services/tasks_service.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_reminder_service.dart';

import 'reminder_service_test.dart';
import 'reminder_service_test.mocks.dart';

const String _taskId = 'task-1';
const String _planned = 'task_planned_$_taskId';
const String _habitId = 'habit-1';
const String _passedTimeOfDay = '00:00';
const String _comingTimeOfDay = '23:59';
const List<int> _everyDay = [1, 2, 3, 4, 5, 6, 7];

/// Records every alarm the service sets or cancels.
class _Alarms extends Fake implements IReminderService {
  final calls = <String>[];
  final times = <String, DateTime>{};

  @override
  Future<void> init() async {}

  @override
  Future<void> scheduleReminder({
    required String id,
    required String title,
    required String body,
    required DateTime scheduledDate,
    String? payload,
  }) async {
    calls.add('set $id');
    times[id] = scheduledDate;
  }

  @override
  Future<void> scheduleRecurringReminder({
    required String id,
    required String title,
    required String body,
    required TimeOfDay time,
    required List<int> days,
    String? payload,
  }) async =>
      calls.add('weekly $id ${time.hour}:${time.minute} $days');

  @override
  Future<void> cancelReminders({
    bool Function(String id)? idFilter,
    String? startsWith,
    String? contains,
    String? equals,
  }) async =>
      calls.add('cancel ${equals ?? '${startsWith ?? contains}*'}');
}

void main() {
  late _Alarms alarms;
  late AppDatabase database;
  late DriftTaskRepository tasks;
  late DriftHabitRepository habits;
  late SyncProgressTracker sync;
  late ReminderService service;
  late HabitsService habitsService;
  var isHabitDoneToday = false;

  final tomorrow = DateTime.now().toUtc().add(const Duration(days: 1));
  final anHourAgo = DateTime.now().toUtc().subtract(const Duration(hours: 1));

  setUp(() {
    alarms = _Alarms();
    database = AppDatabase.forTesting();
    tasks = DriftTaskRepository.withDatabase(database);
    habits = DriftHabitRepository.withDatabase(database);
    sync = SyncProgressTracker();
    isHabitDoneToday = false;
    habitsService = HabitsService();

    final translations = MockITranslationService();
    when(translations.translate(any, namedArgs: anyNamed('namedArgs')))
        .thenAnswer((i) => i.positionalArguments.first as String);
    final payloads = MockINotificationPayloadHandler();
    when(payloads.createNavigationPayload(route: anyNamed('route'), arguments: anyNamed('arguments')))
        .thenReturn('payload');
    final calculation = MockIReminderCalculationService();
    when(calculation.calculateReminderDateTime(
      baseDate: anyNamed('baseDate'),
      reminderTime: anyNamed('reminderTime'),
      customOffset: anyNamed('customOffset'),
    )).thenAnswer((i) => i.namedArguments[#baseDate] as DateTime);

    service = ReminderService(
      alarms,
      CallbackMediator()..setHandler((request) => _answer(request, tasks, habits, () => isHabitDoneToday)),
      TasksService(),
      habitsService,
      translations,
      payloads,
      calculation,
      syncProgress: sync,
      taskRepository: tasks,
      habitRepository: habits,
    );
  });

  tearDown(() async {
    service.dispose();
    await database.close();
  });

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 200));

  Future<void> finishSync() async {
    sync
      ..begin('peer')
      ..end('peer');
    await settle();
  }

  Task task({DateTime? plannedDate, ReminderTime reminder = ReminderTime.atTime, String title = 'Call'}) => Task(
        id: _taskId,
        createdDate: anHourAgo,
        title: title,
        plannedDate: plannedDate,
        plannedDateReminderTime: reminder,
      );

  Habit habit({String time = _comingTimeOfDay, List<int> days = _everyDay, bool hasReminder = true}) => Habit(
        id: _habitId,
        createdDate: anHourAgo,
        name: 'Read',
        description: '',
        hasReminder: hasReminder,
        reminderTime: time,
        reminderDays: days.join(','),
        dailyTarget: 1,
      );

  /// Starts the app with what is in the database and forgets the start-up calls.
  Future<void> start() async {
    await service.initialize();
    await settle();
    alarms.calls.clear();
  }

  Iterable<String> cancels() => alarms.calls.where((call) => call.startsWith('cancel'));

  group('tasks', () {
    test('one that arrives is planned once', () async {
      await start();
      await tasks.add(task(plannedDate: tomorrow));

      await finishSync();
      await finishSync();

      expect(alarms.calls, ['set $_planned']);
    });

    test('a time changed there moves the alarm without cancelling it first', () async {
      await tasks.add(task(plannedDate: tomorrow));
      await start();
      final later = tomorrow.add(const Duration(hours: 3));
      await tasks.update(task(plannedDate: later));

      await finishSync();

      expect(alarms.calls, ['set $_planned']);
      expect(alarms.times[_planned]!.difference(later).inSeconds.abs(), lessThan(2));
    });

    test('a sync that changed nothing touches no alarm', () async {
      await tasks.add(task(plannedDate: tomorrow));
      await habits.add(habit());
      await start();

      await finishSync();

      expect(alarms.calls, isEmpty);
    });

    test('one completed there loses its alarm, once', () async {
      await tasks.add(task(plannedDate: tomorrow));
      await start();
      await tasks.update(task(plannedDate: tomorrow)..markCompleted());

      await finishSync();
      final afterFirst = cancels().length;
      await finishSync();

      expect(cancels(), contains('cancel $_planned'));
      expect(cancels().length, afterFirst);
    });

    test('one deleted there loses its alarm', () async {
      await tasks.add(task(plannedDate: tomorrow));
      await start();
      await tasks.delete(task(plannedDate: tomorrow));

      await finishSync();

      expect(cancels(), contains('cancel $_planned'));
    });

    test('a date removed there cancels the pending alarm', () async {
      await tasks.add(task(plannedDate: tomorrow));
      await start();
      await tasks.update(task());

      await finishSync();

      expect(alarms.calls, ['cancel $_planned']);
    });

    test('a reminder already shown stays when it is switched off or renamed there', () async {
      await tasks.add(task(plannedDate: anHourAgo));
      await start();

      await tasks.update(task(plannedDate: anHourAgo, title: 'Call back'));
      await finishSync();
      await tasks.update(task(plannedDate: anHourAgo, reminder: ReminderTime.none));
      await finishSync();

      expect(alarms.calls, isEmpty);
    });

    test('a reminder already shown and moved to later there is set again without removing it', () async {
      await tasks.add(task(plannedDate: anHourAgo));
      await start();
      await tasks.update(task(plannedDate: tomorrow));

      await finishSync();

      expect(alarms.calls, ['set $_planned']);
    });

    test('a pending alarm moved into the past there is cancelled', () async {
      await tasks.add(task(plannedDate: tomorrow));
      await start();
      await tasks.update(task(plannedDate: anHourAgo));

      await finishSync();

      expect(alarms.calls, ['cancel $_planned']);
    });

    test('one that arrives with its time passed is not shown late', () async {
      await start();
      await tasks.add(task(plannedDate: anHourAgo));

      await finishSync();

      expect(alarms.calls, isEmpty);
    });

    test('completed while the app was closed: the old alarm is cancelled at start', () async {
      await tasks.add(task(plannedDate: tomorrow)..markCompleted());

      await service.initialize();

      expect(cancels(), contains('cancel $_planned'));
    });

    test('a shown reminder goes when the task is completed there', () async {
      await tasks.add(task(plannedDate: anHourAgo));
      await start();
      await tasks.update(task(plannedDate: anHourAgo)..markCompleted());

      await finishSync();

      expect(cancels(), contains('cancel $_planned'));
    });
  });

  group('habits', () {
    final today = DateTime.now().weekday;
    final anotherDay = today % 7 + 1;

    test('one that arrives is planned', () async {
      await start();
      await habits.add(habit());

      await finishSync();

      expect(alarms.calls, ['weekly habit_$_habitId 23:59 $_everyDay']);
    });

    test('a time changed there is set again without cancelling', () async {
      await habits.add(habit());
      await start();
      await habits.update(habit(time: '23:58'));

      await finishSync();

      expect(alarms.calls, ['weekly habit_$_habitId 23:58 $_everyDay']);
    });

    test('a day removed there cancels that day only', () async {
      await habits.add(habit());
      await start();
      final remaining = _everyDay.where((day) => day != anotherDay).toList();
      await habits.update(habit(days: remaining));

      await finishSync();

      expect(alarms.calls, ['cancel habit_${_habitId}_day_$anotherDay', 'weekly habit_$_habitId 23:59 $remaining']);
    });

    // Today's key can already hold next week's alarm, set by a start after the time passed.
    test('switched off there: every day goes, also today after its time', () async {
      await habits.add(habit(time: _passedTimeOfDay));
      await start();
      await habits.update(habit(time: _passedTimeOfDay, hasReminder: false));

      await finishSync();

      expect(cancels(), containsAll([for (final day in _everyDay) 'cancel habit_${_habitId}_day_$day']));
    });

    test('deleted there loses every alarm', () async {
      await habits.add(habit(time: _passedTimeOfDay));
      await start();
      await habits.delete(habit());

      await finishSync();

      expect(cancels(), contains('cancel habit_$_habitId*'));
    });

    final weeklyCall = 'weekly habit_$_habitId 23:59 $_everyDay';
    final cancelToday = 'cancel habit_${_habitId}_day_$today';

    for (final (name, time) in [('before', _comingTimeOfDay), ('after', _passedTimeOfDay)]) {
      test('done today on the other device $name its time cancels today only, once', () async {
        await habits.add(habit(time: time));
        await start();
        isHabitDoneToday = true;

        await finishSync();
        await finishSync();

        expect(alarms.calls, [cancelToday]);
      });
    }

    test('done yesterday is set again by the next session', () async {
      await habits.add(habit());
      await start();
      isHabitDoneToday = true;
      await finishSync();
      alarms.calls.clear();
      isHabitDoneToday = false;

      await finishSync();

      expect(alarms.calls, [weeklyCall]);
    });

    test('done today at start sets the other days', () async {
      await habits.add(habit());
      isHabitDoneToday = true;
      await service.initialize();
      await settle();

      expect(alarms.calls, [weeklyCall, cancelToday]);
    });

    test('done today on this device cancels today only', () async {
      await habits.add(habit());
      await start();
      isHabitDoneToday = true;

      habitsService.notifyHabitRecordAdded(_habitId);
      await settle();
      // The notifier reports one record twice.
      expect(alarms.calls.toSet(), {cancelToday});
      alarms.calls.clear();

      await finishSync();

      expect(alarms.calls, isEmpty);
    });
  });
}

Future<dynamic> _answer(
  dynamic request,
  DriftTaskRepository tasks,
  DriftHabitRepository habits,
  bool Function() isHabitDoneToday,
) async {
  if (request is GetListTasksQuery) {
    final items = [
      for (final task in await tasks.getAll())
        TaskListItem(
          id: task.id,
          title: task.title,
          priority: task.priority,
          isCompleted: task.isCompleted,
          plannedDate: task.plannedDate,
          plannedDateReminderTime: task.plannedDateReminderTime,
        )
    ];
    return GetListTasksQueryResponse(items: items, totalItemCount: items.length, pageIndex: 0, pageSize: 1000);
  }
  if (request is GetTaskQuery) {
    final task = (await tasks.getById(request.id))!;
    return GetTaskQueryResponse(
      id: task.id,
      createdDate: task.createdDate,
      title: task.title,
      plannedDate: task.plannedDate,
      plannedDateReminderTime: task.plannedDateReminderTime,
      completedAt: task.completedAt,
      parentTaskId: task.parentTaskId,
      totalDuration: 0,
      subTasksCompletionPercentage: 0,
      subTasks: const [],
    );
  }
  if (request is GetListHabitsQuery) {
    final items = [
      for (final habit in await habits.getAll())
        HabitListItem(
          id: habit.id,
          name: habit.name,
          hasReminder: habit.hasReminder,
          reminderTime: habit.reminderTime,
          reminderDays: habit.getReminderDaysAsList(),
          dailyTarget: habit.dailyTarget,
        )
    ];
    return GetListHabitsQueryResponse(items: items, totalItemCount: items.length, pageIndex: 0, pageSize: 1000);
  }
  if (request is GetListHabitRecordsQuery) {
    final now = DateTime.now();
    final records = [
      if (isHabitDoneToday())
        HabitRecordListItem(id: 'record-1', date: now, occurredAt: now, status: HabitRecordStatus.complete)
    ];
    return GetListHabitRecordsQueryResponse(
        items: records, totalItemCount: records.length, pageIndex: 0, pageSize: 1000);
  }
  if (request is GetHabitQuery) {
    final habit = (await habits.getById(request.id!))!;
    return GetHabitQueryResponse(
      id: habit.id,
      createdDate: habit.createdDate,
      name: habit.name,
      description: habit.description,
      hasReminder: habit.hasReminder,
      reminderTime: habit.reminderTime,
      reminderDays: habit.getReminderDaysAsList(),
      dailyTarget: habit.dailyTarget,
      statistics: HabitStatistics(
        overallScore: 0,
        monthlyScore: 0,
        yearlyScore: 0,
        totalRecords: 0,
        monthlyScores: [],
        topStreaks: [],
        yearlyFrequency: {},
      ),
    );
  }
  return null;
}
