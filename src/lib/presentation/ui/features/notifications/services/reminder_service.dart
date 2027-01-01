import 'dart:async';
import 'package:flutter/material.dart';
import 'package:whph/core/application/features/habits/services/i_habit_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_repository.dart';
import 'package:whph/core/application/features/sync/services/sync_progress_tracker.dart';
import 'package:whph/core/application/features/sync/models/sync_status.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/habits/queries/get_habit_query.dart';
import 'package:whph/core/application/features/habits/queries/get_list_habit_records_query.dart';
import 'package:whph/core/application/features/habits/queries/get_list_habits_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_tasks_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_query.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_reminder_calculation_service.dart';
import 'package:acore/acore.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/habits/habit_record_status.dart';
import 'package:whph/core/domain/features/habits/habit_type.dart';
import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/infrastructure/shared/features/notification/abstractions/i_notification_payload_handler.dart';
import 'package:whph/presentation/ui/features/habits/constants/habit_translation_keys.dart';
import 'package:whph/presentation/ui/features/habits/pages/habits_page.dart';
import 'package:whph/presentation/ui/features/habits/services/habits_service.dart';
import 'package:whph/presentation/ui/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/presentation/ui/features/tasks/pages/tasks_page.dart';
import 'package:whph/presentation/ui/features/tasks/services/tasks_service.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_reminder_service.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';
import 'package:whph/presentation/ui/shared/services/notification_translation_service.dart';

/// A task reminder as last planned. One whose time has passed stands for a notification that may be on screen.
typedef _TaskReminder = ({DateTime time, DateTime date, String title});
typedef _TaskReminders = ({_TaskReminder? planned, _TaskReminder? deadline});

/// A habit reminder as last planned; [days] are the weekdays, comma-separated. [doneWeekday] is the day whose alarm
/// was cancelled because the habit was done, and is null once it is set again.
typedef _HabitReminder = ({TimeOfDay time, String days, String name, int? doneWeekday});

class ReminderService {
  final IReminderService _reminderService;
  final Mediator _mediator;
  final TasksService _tasksService;
  final HabitsService _habitsService;
  final ITranslationService _translationService;
  final INotificationPayloadHandler _notificationPayloadHandler;
  final IReminderCalculationService _reminderCalculationService;
  final SyncProgressTracker? _syncProgress;
  final ITaskRepository? _taskRepository;
  final IHabitRepository? _habitRepository;
  StreamSubscription<SyncStatus>? _syncStatusSubscription;
  final Map<String, _TaskReminders> _taskReminders = {};
  final Map<String, _HabitReminder> _habitReminders = {};
  // Alarms already cancelled, so that a finished or deleted item is not cancelled again after every session.
  final Set<String> _silencedTaskIds = {};
  final Set<String> _silencedHabitIds = {};
  Future<void> _replanQueue = Future<void>.value();
  late final NotificationTranslationService _notificationTranslationService;

  ReminderService(
    this._reminderService,
    this._mediator,
    this._tasksService,
    this._habitsService,
    this._translationService,
    this._notificationPayloadHandler,
    this._reminderCalculationService, {
    SyncProgressTracker? syncProgress,
    ITaskRepository? taskRepository,
    IHabitRepository? habitRepository,
  })  : _syncProgress = syncProgress,
        _taskRepository = taskRepository,
        _habitRepository = habitRepository {
    _notificationTranslationService = NotificationTranslationService(_translationService);
  }

  Future<void> initialize() async {
    await _reminderService.init();
    await _notificationTranslationService.initialize();

    _tasksService.onTaskCreated.addListener(_handleTaskCreated);
    _tasksService.onTaskUpdated.addListener(_handleTaskUpdated);
    _tasksService.onTaskDeleted.addListener(_handleTaskDeleted);
    _tasksService.onTaskCompleted.addListener(_handleTaskCompleted);

    _habitsService.onHabitCreated.addListener(_handleHabitCreated);
    _habitsService.onHabitUpdated.addListener(_handleHabitUpdated);
    _habitsService.onHabitDeleted.addListener(_handleHabitDeleted);
    _habitsService.onHabitRecordAdded.addListener(_handleHabitRecordAdded);
    _habitsService.onHabitRecordRemoved.addListener(_handleHabitRecordRemoved);

    await _scheduleExistingHabitReminders();
    await _scheduleExistingTaskReminders();

    // A sync raises no task or habit event, so the alarms are brought up to date when a session ends.
    _syncStatusSubscription = _syncProgress?.changes
        .where((status) => status.state == SyncState.idle)
        .listen((_) => unawaited(_replanReminders()));
    // Also covers what was finished or deleted while the app was closed.
    await _replanReminders();
  }

  /// Sets or cancels only the alarms that no longer match the database. One pass at a time, as sessions can end
  /// while the previous pass still runs.
  Future<void> _replanReminders() => _replanQueue = _replanQueue.then((_) async {
        await _replanTaskReminders();
        await _replanHabitReminders();
      });

  Future<void> _replanTaskReminders() async {
    final repository = _taskRepository;
    if (repository == null) return;
    try {
      final now = DateTime.now().toUtc();
      final upcoming = await repository.getAll(
        includeDeleted: true,
        customWhereFilter: CustomWhereFilter('(planned_date > ? OR deadline_date > ?)', [now, now]),
      );
      // The planned ids too: a date removed on the other device takes a task out of the query.
      for (final id in {..._taskReminders.keys, for (final task in upcoming) task.id}) {
        // Read again: an Undo may have brought the task back since the list was read.
        final task = await repository.getById(id, includeDeleted: true);
        if (task != null && !task.isDeleted && !task.isCompleted) {
          await _replanTask(task);
        } else if (!_silencedTaskIds.contains(id)) {
          await cancelTaskReminders(id);
        }
      }
    } catch (error, stackTrace) {
      Logger.error('ReminderService: Could not bring task reminders up to date', error: error, stackTrace: stackTrace);
    }
  }

  Future<void> _replanTask(Task task) async {
    final previous = _taskReminders[task.id];
    final next = _taskRemindersOf(task);
    if (next == previous) return;

    await _replaceTaskAlarm(_plannedReminderKey(task.id), previous?.planned, next.planned, (reminder) {
      return _schedulePlannedNotification(task.id, reminder);
    });
    await _replaceTaskAlarm(_deadlineReminderKey(task.id), previous?.deadline, next.deadline, (reminder) {
      return _scheduleDeadlineNotification(task.id, reminder);
    });
    _rememberTask(task.id, next);
  }

  /// Cancelling also removes a shown notification, so only a pending alarm is cancelled. Setting the same key
  /// again replaces a pending alarm and leaves a shown notification in place.
  Future<void> _replaceTaskAlarm(
    String key,
    _TaskReminder? previous,
    _TaskReminder? next,
    Future<void> Function(_TaskReminder reminder) schedule,
  ) async {
    if (next == previous) return;

    final now = DateTime.now();
    if (next != null && next.time.isAfter(now)) {
      await schedule(next);
    } else if (previous != null && previous.time.isAfter(now)) {
      await cancelEntityReminders(equals: key);
    }
  }

  _TaskReminders _taskRemindersOf(Task task) => (
        planned: _taskReminderOf(
            task.title, task.plannedDate, task.plannedDateReminderTime, task.plannedDateReminderCustomOffset),
        deadline: _taskReminderOf(
            task.title, task.deadlineDate, task.deadlineDateReminderTime, task.deadlineDateReminderCustomOffset),
      );

  _TaskReminder? _taskReminderOf(String title, DateTime? date, ReminderTime reminderTime, int? customOffset) {
    if (date == null || reminderTime == ReminderTime.none) return null;

    final time = _reminderCalculationService.calculateReminderDateTime(
      baseDate: date,
      reminderTime: reminderTime,
      customOffset: customOffset,
    );
    return time == null ? null : (time: time, date: date, title: title);
  }

  void _rememberTask(String taskId, _TaskReminders reminders) {
    _silencedTaskIds.remove(taskId);
    if (reminders.planned == null && reminders.deadline == null) {
      _taskReminders.remove(taskId);
    } else {
      _taskReminders[taskId] = reminders;
    }
  }

  Future<void> _replanHabitReminders() async {
    final repository = _habitRepository;
    if (repository == null) return;
    try {
      for (final listed in await repository.getAll(includeDeleted: true)) {
        // Read again: the habit may have been edited or deleted on this device since the list was read.
        final habit = await repository.getById(listed.id, includeDeleted: true);
        if (habit != null) await _replanHabit(habit);
      }
    } catch (error, stackTrace) {
      Logger.error('ReminderService: Could not bring habit reminders up to date', error: error, stackTrace: stackTrace);
    }
  }

  Future<void> _replanHabit(Habit habit) async {
    final previous = _habitReminders[habit.id];
    if (habit.isDeleted) {
      final mayHaveAlarms = previous != null || (habit.hasReminder && !_silencedHabitIds.contains(habit.id));
      if (mayHaveAlarms) await cancelHabitReminders(habit.id);
      return;
    }

    final next = await _habitReminderOf(habit);
    if (next == previous) return;

    if (previous != null && next != null && _isOnlyNewlyDone(previous, next)) {
      await _cancelTodaysHabitReminder(habit.id);
      return;
    }

    if (previous != null) await _cancelRemovedHabitDays(habit.id, previous, next);
    if (next == null) {
      _habitReminders.remove(habit.id);
    } else {
      await scheduleHabitReminder(habit, cancelExisting: false);
    }
  }

  Future<_HabitReminder?> _habitReminderOf(Habit habit) async {
    if (habit.isArchived || !habit.hasReminder || habit.reminderTime == null) return null;

    final time = habit.getReminderTimeOfDay();
    final days = habit.getReminderDaysAsList();
    // Without stored days there is nothing to compare with; what was planned stays.
    if (days.isEmpty) return _habitReminders[habit.id];
    if (time == null) return null;

    final doneWeekday = await _isHabitDailyTargetMet(habit) ? DateTime.now().weekday : null;
    return (time: time, days: days.join(','), name: habit.name, doneWeekday: doneWeekday);
  }

  bool _isOnlyNewlyDone(_HabitReminder previous, _HabitReminder next) =>
      previous.doneWeekday == null &&
      next.doneWeekday != null &&
      previous.time == next.time &&
      previous.days == next.days &&
      previous.name == next.name;

  /// Cancels today's alarm and notification only: nothing would set the other weekdays again before the next
  /// start or session.
  Future<void> _cancelTodaysHabitReminder(String habitId) async {
    final today = DateTime.now().weekday;
    await cancelEntityReminders(equals: 'habit_${habitId}_day_$today');

    final plan = _habitReminders[habitId];
    if (plan == null) return;
    _habitReminders[habitId] = (time: plan.time, days: plan.days, name: plan.name, doneWeekday: today);
  }

  /// Cancels the weekdays no longer wanted. Today's goes too, as its key can already hold next week's alarm.
  Future<void> _cancelRemovedHabitDays(String habitId, _HabitReminder previous, _HabitReminder? next) async {
    final keptDays = next?.days.split(',').toSet() ?? const <String>{};

    for (final day in previous.days.split(',').where((day) => !keptDays.contains(day))) {
      await cancelEntityReminders(equals: 'habit_${habitId}_day_$day');
    }
    // The desktop also keeps a weekly configuration under the habit key.
    if (next == null) await cancelEntityReminders(equals: 'habit_$habitId');
  }

  void dispose() {
    unawaited(_syncStatusSubscription?.cancel());
    _tasksService.onTaskCreated.removeListener(_handleTaskCreated);
    _tasksService.onTaskUpdated.removeListener(_handleTaskUpdated);
    _tasksService.onTaskDeleted.removeListener(_handleTaskDeleted);
    _tasksService.onTaskCompleted.removeListener(_handleTaskCompleted);

    _habitsService.onHabitCreated.removeListener(_handleHabitCreated);
    _habitsService.onHabitUpdated.removeListener(_handleHabitUpdated);
    _habitsService.onHabitDeleted.removeListener(_handleHabitDeleted);
    _habitsService.onHabitRecordAdded.removeListener(_handleHabitRecordAdded);
    _habitsService.onHabitRecordRemoved.removeListener(_handleHabitRecordRemoved);
  }

  Future<void> _scheduleExistingHabitReminders() async {
    try {
      final habitsResponse = await _mediator.send<GetListHabitsQuery, GetListHabitsQueryResponse>(
        GetListHabitsQuery(pageIndex: 0, pageSize: 1000),
      );

      for (final habitItem in habitsResponse.items) {
        if (habitItem.isArchived) continue;

        if (habitItem.hasReminder && habitItem.reminderTime != null) {
          final habitResponse = await _mediator.send<GetHabitQuery, GetHabitQueryResponse>(
            GetHabitQuery(id: habitItem.id),
          );

          await scheduleHabitReminder(habitResponse, cancelExisting: false);
        }
      }
    } catch (e) {
      // Silently skip errors during initial reminder scheduling
    }
  }

  Future<void> _scheduleExistingTaskReminders() async {
    try {
      final tasksResponse = await _mediator.send<GetListTasksQuery, GetListTasksQueryResponse>(
        GetListTasksQuery(pageIndex: 0, pageSize: 1000),
      );

      for (final taskItem in tasksResponse.items) {
        if (taskItem.isCompleted) continue;

        final hasPlannedDateReminder =
            taskItem.plannedDate != null && taskItem.plannedDateReminderTime != ReminderTime.none;
        final hasDeadlineDateReminder =
            taskItem.deadlineDate != null && taskItem.deadlineDateReminderTime != ReminderTime.none;

        if (hasPlannedDateReminder || hasDeadlineDateReminder) {
          final taskResponse = await _mediator.send<GetTaskQuery, GetTaskQueryResponse>(
            GetTaskQuery(id: taskItem.id),
          );

          await scheduleTaskReminder(taskResponse);
        }
      }
    } catch (e) {
      // Silently skip errors during initial reminder scheduling
    }
  }

  void _handleTaskCreated() async {
    final taskId = _tasksService.onTaskCreated.value;
    if (taskId == null) return;

    final taskResponse = await _mediator.send<GetTaskQuery, GetTaskQueryResponse>(
      GetTaskQuery(id: taskId),
    );

    await scheduleTaskReminder(taskResponse);
  }

  void _handleTaskUpdated() async {
    final taskId = _tasksService.onTaskUpdated.value;
    if (taskId == null) return;

    final taskResponse = await _mediator.send<GetTaskQuery, GetTaskQueryResponse>(
      GetTaskQuery(id: taskId),
    );

    await scheduleTaskReminder(taskResponse);
  }

  void _handleTaskDeleted() async {
    final taskId = _tasksService.onTaskDeleted.value;
    if (taskId == null) return;

    await cancelTaskReminders(taskId);
  }

  void _handleHabitCreated() async {
    final habitId = _habitsService.onHabitCreated.value;
    if (habitId == null) return;

    final habitResponse = await _mediator.send<GetHabitQuery, GetHabitQueryResponse>(
      GetHabitQuery(id: habitId),
    );

    await scheduleHabitReminder(habitResponse);
  }

  void _handleHabitUpdated() async {
    final habitId = _habitsService.onHabitUpdated.value;
    if (habitId == null) return;

    final habitResponse = await _mediator.send<GetHabitQuery, GetHabitQueryResponse>(
      GetHabitQuery(id: habitId),
    );

    if (habitResponse.hasReminder) {
      if (habitResponse.getReminderDaysAsList().isEmpty) {
        habitResponse.setReminderDaysFromList(List.generate(7, (index) => index + 1));
      }
    }

    await scheduleHabitReminder(habitResponse);
  }

  void _handleHabitDeleted() async {
    final habitId = _habitsService.onHabitDeleted.value;
    if (habitId == null) return;

    await cancelHabitReminders(habitId);
  }

  void _handleHabitRecordAdded() async {
    final habitId = _habitsService.onHabitRecordAdded.value;
    if (habitId == null) return;

    try {
      final habit = await _mediator.send<GetHabitQuery, GetHabitQueryResponse>(
        GetHabitQuery(id: habitId),
      );

      if (!habit.hasReminder || habit.reminderTime == null) return;

      if (await _isHabitDailyTargetMet(habit)) {
        await _cancelTodaysHabitReminder(habitId);
        Logger.debug('ReminderService: Cancelled today\'s habit reminder for $habitId — daily target met');
      }
    } catch (e) {
      Logger.error('ReminderService: Error handling habit record added: $e');
    }
  }

  void _handleHabitRecordRemoved() async {
    final habitId = _habitsService.onHabitRecordRemoved.value;
    if (habitId == null) return;

    try {
      final habit = await _mediator.send<GetHabitQuery, GetHabitQueryResponse>(
        GetHabitQuery(id: habitId),
      );

      if (!habit.hasReminder || habit.reminderTime == null) return;

      if (!(await _isHabitDailyTargetMet(habit))) {
        await scheduleHabitReminder(habit);
        Logger.debug('ReminderService: Re-scheduled habit reminder for $habitId — daily target no longer met');
      }
    } catch (e) {
      Logger.error('ReminderService: Error handling habit record removed: $e');
    }
  }

  void _handleTaskCompleted() async {
    final taskId = _tasksService.onTaskCompleted.value;
    if (taskId == null) return;

    await cancelRemindersForCompletedTask(taskId);

    Logger.debug('ReminderService: Completed task reminder cancellation for task: $taskId');
  }

  Future<void> scheduleTaskReminder(Task task) async {
    if (task.isCompleted || task.isDeleted) {
      await cancelTaskReminders(task.id);
      return;
    }

    _rememberTask(task.id, _taskRemindersOf(task));

    if (task.plannedDate != null && task.plannedDateReminderTime != ReminderTime.none) {
      final reminderTime = _reminderCalculationService.calculateReminderDateTime(
        baseDate: task.plannedDate,
        reminderTime: task.plannedDateReminderTime,
        customOffset: task.plannedDateReminderCustomOffset,
      );

      if (reminderTime == null) {
        Logger.warning('ReminderService: Failed to calculate planned reminder time for task ${task.id}');
        Logger.debug('ReminderService: Cancelling planned reminder for task ${task.id} due to calculation failure');
        await cancelEntityReminders(equals: _plannedReminderKey(task.id));
        return;
      }

      if (reminderTime.isAfter(DateTime.now())) {
        // Cancel existing reminder only when scheduling a new future one (preserves past notifications)
        await cancelEntityReminders(equals: _plannedReminderKey(task.id));

        await _schedulePlannedNotification(task.id, (time: reminderTime, date: task.plannedDate!, title: task.title));
      } else {
        Logger.debug('ReminderService: Skipping planned scheduling for task ${task.id} because time is in the past.');
      }
    } else {
      Logger.debug(
          'ReminderService: Cancelling planned reminder for task ${task.id} because it is disabled or invalid. PlannedDate: ${task.plannedDate}, ReminderTime: ${task.plannedDateReminderTime}');
      await cancelEntityReminders(equals: _plannedReminderKey(task.id));
    }

    if (task.deadlineDate != null && task.deadlineDateReminderTime != ReminderTime.none) {
      final reminderTime = _reminderCalculationService.calculateReminderDateTime(
        baseDate: task.deadlineDate,
        reminderTime: task.deadlineDateReminderTime,
        customOffset: task.deadlineDateReminderCustomOffset,
      );

      if (reminderTime == null) {
        Logger.warning('ReminderService: Failed to calculate deadline reminder time for task ${task.id}');
        Logger.debug('ReminderService: Cancelling deadline reminder for task ${task.id} due to calculation failure');
        await cancelEntityReminders(equals: _deadlineReminderKey(task.id));
        return;
      }

      if (reminderTime.isAfter(DateTime.now())) {
        // Cancel existing reminder only when scheduling a new future one (preserves past notifications)
        await cancelEntityReminders(equals: _deadlineReminderKey(task.id));

        await _scheduleDeadlineNotification(task.id, (time: reminderTime, date: task.deadlineDate!, title: task.title));
      } else {
        Logger.debug('ReminderService: Skipping deadline scheduling for task ${task.id} because time is in the past.');
      }
    } else {
      Logger.debug(
          'ReminderService: Cancelling deadline reminder for task ${task.id} because it is disabled or invalid. DeadlineDate: ${task.deadlineDate}, ReminderTime: ${task.deadlineDateReminderTime}');
      await cancelEntityReminders(equals: _deadlineReminderKey(task.id));
    }
  }

  Future<void> _schedulePlannedNotification(String taskId, _TaskReminder reminder) => _scheduleTaskNotification(
        taskId,
        _plannedReminderKey(taskId),
        reminder,
        titleKey: TaskTranslationKeys.notificationReminderTitle,
        bodyKey: TaskTranslationKeys.notificationPlannedMessage,
      );

  Future<void> _scheduleDeadlineNotification(String taskId, _TaskReminder reminder) => _scheduleTaskNotification(
        taskId,
        _deadlineReminderKey(taskId),
        reminder,
        titleKey: TaskTranslationKeys.notificationDeadlineTitle,
        bodyKey: TaskTranslationKeys.notificationDeadlineMessage,
      );

  Future<void> _scheduleTaskNotification(
    String taskId,
    String key,
    _TaskReminder reminder, {
    required String titleKey,
    required String bodyKey,
  }) async {
    final notificationStrings = _notificationTranslationService.preTranslateNotificationStrings(
      titleKey: titleKey,
      bodyKey: bodyKey,
      titleArgs: {'title': reminder.title},
      bodyArgs: {'time': _formatTime(reminder.date)},
    );

    await scheduleReminder(
      id: key,
      title: notificationStrings.title,
      body: notificationStrings.body,
      scheduledDate: reminder.time,
      payload: _notificationPayloadHandler.createNavigationPayload(
        route: TasksPage.route,
        arguments: {'taskId': taskId},
      ),
    );
  }

  Future<void> scheduleHabitReminder(Habit habit, {bool cancelExisting = true}) async {
    if (cancelExisting) {
      await cancelHabitReminders(habit.id);
    }

    if (habit.isArchived || habit.isDeleted) return;

    if (habit.hasReminder && habit.reminderTime != null) {
      final reminderDaysList = habit.getReminderDaysAsList();
      if (reminderDaysList.isEmpty) return;

      final timeOfDay = habit.getReminderTimeOfDay();
      if (timeOfDay != null) {
        try {
          // Pre-translate for background notification delivery
          final notificationStrings = _notificationTranslationService.preTranslateNotificationStrings(
            titleKey: HabitTranslationKeys.notificationReminderTitle,
            bodyKey: HabitTranslationKeys.notificationReminderMessage,
            titleArgs: {'name': habit.name},
            bodyArgs: {'name': habit.name},
          );

          await scheduleRecurringReminder(
            id: 'habit_${habit.id}',
            title: notificationStrings.title,
            body: notificationStrings.body,
            time: timeOfDay,
            days: reminderDaysList,
            payload: _notificationPayloadHandler.createNavigationPayload(
              route: HabitsPage.route,
              arguments: {
                'habitId': habit.id,
                'habitType': habit.type.name,
              },
            ),
          );
          _silencedHabitIds.remove(habit.id);
          _habitReminders[habit.id] =
              (time: timeOfDay, days: reminderDaysList.join(','), name: habit.name, doneWeekday: null);
          if (await _isHabitDailyTargetMet(habit)) await _cancelTodaysHabitReminder(habit.id);
        } catch (error, stackTrace) {
          Logger.error(
            'ReminderService: Failed to schedule habit reminder: ${habit.id}',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
  }

  Future<void> scheduleReminder({
    required String id,
    required String title,
    required String body,
    required DateTime scheduledDate,
    String? payload,
  }) async {
    final localScheduledDate = DateTimeHelper.toLocalDateTime(scheduledDate);
    if (localScheduledDate.isAfter(DateTime.now())) {
      await _reminderService.scheduleReminder(
        id: id,
        title: title,
        body: body,
        scheduledDate: localScheduledDate,
        payload: payload,
      );
    }
  }

  Future<void> scheduleRecurringReminder({
    required String id,
    required String title,
    required String body,
    required TimeOfDay time,
    required List<int> days,
    String? payload,
  }) async {
    if (days.isNotEmpty) {
      await _reminderService.scheduleRecurringReminder(
        id: id,
        title: title,
        body: body,
        time: time,
        days: days,
        payload: payload,
      );
    }
  }

  Future<void> cancelEntityReminders({
    bool Function(String id)? idFilter,
    String? startsWith,
    String? contains,
    String? equals,
  }) async {
    await _reminderService.cancelReminders(
      idFilter: idFilter,
      startsWith: startsWith,
      contains: contains,
      equals: equals,
    );
  }

  Future<void> cancelTaskReminders(String taskId) async {
    _taskReminders.remove(taskId);
    _silencedTaskIds.add(taskId);
    await cancelEntityReminders(contains: taskId);
    await cancelEntityReminders(equals: _plannedReminderKey(taskId));
    await cancelEntityReminders(equals: _deadlineReminderKey(taskId));
  }

  Future<void> cancelHabitReminders(String habitId) async {
    _habitReminders.remove(habitId);
    _silencedHabitIds.add(habitId);
    await cancelEntityReminders(startsWith: 'habit_$habitId');
  }

  Future<bool> _isHabitDailyTargetMet(Habit habit) async {
    if (habit.type == HabitType.bad) return false;

    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day);
    final endOfDay = startOfDay.add(const Duration(days: 1)).subtract(const Duration(microseconds: 1));

    final recordsResponse = await _mediator.send<GetListHabitRecordsQuery, GetListHabitRecordsQueryResponse>(
      GetListHabitRecordsQuery(
        habitId: habit.id,
        startDate: startOfDay,
        endDate: endOfDay,
        pageIndex: 0,
        pageSize: 1000,
      ),
    );

    final completedCount = recordsResponse.items.where((r) => r.status == HabitRecordStatus.complete).length;
    return habit.isDailyTargetMet(completedCount);
  }

  Future<void> cancelRemindersForCompletedTask(String taskId) async {
    await cancelTaskReminders(taskId);
    await _reminderService.cancelReminders(equals: _plannedReminderKey(taskId));
    await _reminderService.cancelReminders(equals: _deadlineReminderKey(taskId));
    await _reminderService.cancelReminders(startsWith: 'task_', contains: taskId);
  }

  Future<void> refreshAllRemindersForLanguageChange() async {
    try {
      await _notificationTranslationService.initialize();
      // Don't cancel existing notifications — that would remove visible past reminders from the tray.
      // scheduleTaskReminder cancels & reschedules each future reminder, preserving past ones.
      await _scheduleExistingHabitReminders();
      await _scheduleExistingTaskReminders();
    } catch (e) {
      Logger.error('ReminderService: Error refreshing reminders for language change: $e');
    }
  }

  String _formatTime(DateTime dateTime) {
    final localDateTime = DateTimeHelper.toLocalDateTime(dateTime);
    return '${localDateTime.hour.toString().padLeft(2, '0')}:${localDateTime.minute.toString().padLeft(2, '0')}';
  }

  String _plannedReminderKey(String taskId) => 'task_planned_$taskId';

  String _deadlineReminderKey(String taskId) => 'task_deadline_$taskId';
}
