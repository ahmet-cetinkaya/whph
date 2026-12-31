import 'package:whph/core/domain/features/tasks/task.dart';
import 'package:whph/core/application/features/tasks/constants/task_translation_keys.dart' as application;

class TaskTranslationKeys extends application.TaskTranslationKeys {
  // Task list
  static const String getTasksError = 'tasks.errors.get_tasks';
  // Pomodoro
  static const String pomodoroNotificationTitle = 'tasks.pomodoro.notifications.title';
  static const String pomodoroWorkSessionCompleted = 'tasks.pomodoro.notifications.work_completed';
  static const String pomodoroBreakSessionCompleted = 'tasks.pomodoro.notifications.break_completed';
  static const String pomodoroLongBreakSessionCompleted = 'tasks.pomodoro.notifications.long_break_completed';
  static const String pomodoroStartBreak = 'tasks.pomodoro.notifications.start_break';
  static const String pomodoroStartWork = 'tasks.pomodoro.notifications.start_work';
  static const String pomodoroTimeRemainingPrefix = 'tasks.pomodoro.notifications.time_remaining_prefix';
  static const String pomodoroTimerCompleted = 'tasks.pomodoro.notifications.timer_completed';
  static const String pomodoroSystemTrayTimerRunning = 'tasks.pomodoro.system_tray.timer_running';
  static const String pomodoroSystemTrayCompleteTitle = 'tasks.pomodoro.system_tray.complete_title';
  static const String pomodoroSystemTrayAppRunning = 'tasks.pomodoro.system_tray.app_running';
  static const String pomodoroSystemTrayTapToOpen = 'tasks.pomodoro.system_tray.tap_to_open';
  static const String pomodoroSettingsLabel = 'tasks.pomodoro.settings.title';
  static const String pomodoroTimerSettingsLabel = 'tasks.pomodoro.settings.timer_label';
  static const String pomodoroWorkLabel = 'tasks.pomodoro.settings.work_duration';
  static const String pomodoroBreakLabel = 'tasks.pomodoro.settings.break_duration';
  static const String pomodoroLongBreakLabel = 'tasks.pomodoro.settings.long_break_duration';
  static const String pomodoroSessionsCountLabel = 'tasks.pomodoro.settings.sessions_before_long_break';
  static const String pomodoroAutoStartBreakLabel = 'tasks.pomodoro.settings.auto_start_break';
  static const String pomodoroAutoStartWorkLabel = 'tasks.pomodoro.settings.auto_start_work';
  static const String pomodoroStopTimer = 'tasks.pomodoro.actions.stop_timer';
  static const String pomodoroAutoStartSectionLabel = 'tasks.pomodoro.settings.auto_start_section';
  static const String pomodoroTickingSoundSectionLabel = 'tasks.pomodoro.settings.ticking_sound_section';
  static const String pomodoroTickingSoundLabel = 'tasks.pomodoro.settings.ticking_sound';
  static const String pomodoroTickingVolumeLabel = 'tasks.pomodoro.settings.ticking_volume';
  static const String pomodoroTickingSpeedLabel = 'tasks.pomodoro.settings.ticking_speed';
  static const String pomodoroKeepScreenAwakeSectionLabel = 'tasks.pomodoro.settings.keep_screen_awake_section';
  static const String pomodoroKeepScreenAwakeLabel = 'tasks.pomodoro.settings.keep_screen_awake';

  // Quick Task
  static const String quickTaskTitle = 'tasks.quick_task.title';
  static const String quickTaskTitleHint = 'tasks.quick_task.title_hint';
  static const String quickTaskTitlePlaceholder = 'tasks.quick_task.title_placeholder';
  static const String quickTaskCreateError = 'tasks.quick_task.create_error';
  static const String quickTaskResetAll = 'tasks.quick_task.reset_all';
  static const String quickTaskLockSettings = 'tasks.quick_task.lock_settings';
  static const String quickTaskLockDescription = 'tasks.quick_task.lock_description';
  static const String taskAddedSuccessfully = 'tasks.quick_task.task_added_successfully';
  static const String quickTaskLock = 'tasks.quick_task.tooltips.lock';
  static const String quickTaskUnlock = 'tasks.quick_task.tooltips.unlock';
  static const String quickTaskMinimize = 'tasks.quick_task.tooltips.minimize';
  static const String quickTaskRestore = 'tasks.quick_task.tooltips.restore';

  // Estimated Time Dialog
  static const String estimatedTimeDescription = 'tasks.estimated_time.description';

  // Priority Selection Dialog
  static const String priorityDescription = 'tasks.priority.description';

  // Quick Task Tooltips
  static const String quickTaskEstimatedTime = 'tasks.quick_task.tooltips.estimated_time';
  static const String quickTaskEstimatedTimeDefault = 'tasks.quick_task.tooltips.estimated_time_default';
  static const String quickTaskEstimatedTimeNotSet = 'tasks.quick_task.tooltips.estimated_time_not_set';
  static const String quickTaskPlannedDate = 'tasks.quick_task.tooltips.planned_date';
  static const String quickTaskPlannedDateNotSet = 'tasks.quick_task.tooltips.planned_date_not_set';
  static const String quickTaskDeadlineDate = 'tasks.quick_task.tooltips.deadline_date';
  static const String quickTaskDeadlineDateNotSet = 'tasks.quick_task.tooltips.deadline_date_not_set';

  // Quick Task Reset Confirmation
  static const String quickTaskResetConfirmTitle = 'tasks.quick_task.reset_confirm.title';
  static const String quickTaskResetConfirmMessage = 'tasks.quick_task.reset_confirm.message';
  static const String newTaskDefaultTitle = 'tasks.quick_task.new_task_default_title';

  // Task Add Button
  static const String addTaskButtonTooltip = 'tasks.add_button.tooltip';
  static const String createAndOpenTaskTooltip = 'tasks.add_button.create_and_open_tooltip';

  // Task Card
  static const String taskScheduleTooltip = 'tasks.card.tooltips.schedule';
  static const String taskScheduleToday = 'tasks.card.schedule.today';
  static const String taskScheduleTomorrow = 'tasks.card.schedule.tomorrow';

  // Date Picker Quick Selections
  static const String today = 'tasks.date_picker.quick_selection.today';
  static const String tomorrow = 'tasks.date_picker.quick_selection.tomorrow';
  static const String thisWeekend = 'tasks.date_picker.quick_selection.this_weekend';
  static const String weekend = 'tasks.date_picker.quick_selection.weekend';
  static const String nextWeek = 'tasks.date_picker.quick_selection.next_week';
  static const String nextWeekday = 'tasks.date_picker.quick_selection.next_weekday';
  static const String nextWeekend = 'tasks.date_picker.quick_selection.next_weekend';

  // Task Delete
  static const String taskDeleteTitle = 'tasks.delete.title';
  static const String taskDeleteMessage = 'tasks.delete.message';
  static const String taskDeleteError = 'tasks.delete.error';
  static const String taskDeletedMessage = 'tasks.delete.done';
  static const String taskDeleteUndo = 'tasks.delete.undo';
  static const String taskDeleteUndoError = 'tasks.delete.undo_error';

  static const String trashTitle = 'tasks.trash.title';
  static const String trashEmpty = 'tasks.trash.empty';
  static const String trashLoadError = 'tasks.trash.load_error';
  static const String trashRetry = 'tasks.trash.retry';
  static const String trashRestore = 'tasks.trash.restore';
  static const String trashRestoreError = 'tasks.trash.restore_error';
  static const String trashOldDeletionNotice = 'tasks.trash.old_notice';
  static const String trashSubtaskCount = 'tasks.trash.subtasks';

  // Task Complete
  static const String taskCompleteError = 'tasks.complete.error';

  // Task Filters
  static const String filterByTagsTooltip = 'tasks.filters.tooltips.filter_by_tags';
  static const String searchTasksPlaceholder = 'tasks.filters.search.placeholder';

  // Details
  static const String titleLabel = 'tasks.details.title.label';
  static const String tagsLabel = 'tasks.details.tags.label';
  static const String tagsHint = 'tasks.details.tags.hint';
  static const String priorityLabel = 'tasks.details.priority.label';
  static const String statusLabel = 'tasks.details.status.label';
  static const String plannedDateLabel = 'tasks.details.planned_date.label';
  static const String deadlineDateLabel = 'tasks.details.deadline_date.label';
  static const String completedDateLabel = 'tasks.details.completed_date.label';
  static const String descriptionLabel = 'tasks.details.description.label';
  static const String addDescriptionHint = 'tasks.details.description.hint';
  static const String descriptionContext = 'tasks.details.description.context';

  // Help
  static const String detailsHelpTitle = 'tasks.help.details.title';
  static const String detailsHelpContent = 'tasks.help.details.content';

  // Tasks Page
  static const String tasksPageTitle = 'tasks.page.title';
  static const String completedTasksTitle = 'tasks.page.completed_tasks_title';
  static const String tasksHelpTitle = 'tasks.help.overview.title';
  static const String tasksHelpContent = 'tasks.help.overview.content';
  static const String noTasks = 'tasks.no_tasks';
  static const String allTasksDone = 'tasks.all_tasks_done';

  // Errors
  static const String getTaskError = 'tasks.errors.get_task';
  static const String saveTaskError = 'tasks.errors.save_task';
  static const String addTagError = 'tasks.errors.add_tag';
  static const String removeTagError = 'tasks.errors.remove_tag';
  static const String getTagsError = 'tasks.errors.get_tags';

  // Tooltips
  static const String editTitleTooltip = 'tasks.tooltips.edit_title';
  static const String showCompletedTasksTooltip = 'tasks.tooltips.show_completed_tasks';
  static const String showSubTasksTooltip = 'tasks.tooltips.show_sub_tasks';
  static const String setReminderTooltip = 'tasks.tooltips.set_reminder';
  static const String setReminderWithStatusTooltip = 'tasks.tooltips.set_reminder_with_status';
  static const String reminderHelpText = 'tasks.tooltips.reminder_help_text';
  static const String reminderDateRequiredTooltip = 'tasks.tooltips.reminder_date_required';
  static const String clearDateTooltip = 'tasks.tooltips.clear_date';
  static const String decreaseEstimatedTime = 'tasks.tooltips.decrease_estimated_time';
  static const String increaseEstimatedTime = 'tasks.tooltips.increase_estimated_time';

  // Marathon Mode
  static const String marathon = 'tasks.marathon.label';
  static const String marathonHelpTitle = 'tasks.marathon.help.title';
  static const String marathonHelpContent = 'tasks.marathon.help.content';
  static const String marathonHelpTooltip = 'tasks.marathon.help.tooltip';
  static const String marathonDetailsTitle = 'tasks.marathon.details.title';
  static const String marathonUnpinTaskTooltip = 'tasks.marathon.unpin_task_tooltip';

  // Sub Tasks
  static const String subTasksLabel = 'tasks.details.sub_tasks.label';

  // Parent Task
  static const String parentTaskLabel = 'tasks.details.parent_task.label';
  static const String parentTaskTooltip = 'tasks.details.parent_task.tooltip';

  // Notification Messages
  static const String notificationReminderTitle = 'tasks.notifications.reminder_title';
  static const String notificationDeadlineTitle = 'tasks.notifications.deadline_title';
  static const String notificationPlannedMessage = 'tasks.notifications.planned_message';
  static const String notificationDeadlineMessage = 'tasks.notifications.deadline_message';

  // Reminder Types and Labels
  static const String reminderNone = 'tasks.reminder.none';
  static const String reminderAtTime = 'tasks.reminder.at_time';
  static const String reminderFiveMinutesBefore = 'tasks.reminder.five_minutes_before';
  static const String reminderFifteenMinutesBefore = 'tasks.reminder.fifteen_minutes_before';
  static const String reminderOneHourBefore = 'tasks.reminder.one_hour_before';
  static const String reminderOneDayBefore = 'tasks.reminder.one_day_before';
  static const String reminderDateLabel = 'tasks.reminder.label';
  static const String reminderDeadlineLabel = 'tasks.reminder.deadline_reminder_label';
  static const String reminderSectionTitle = 'tasks.reminder.section_title';
  static const String reminderCustom = 'tasks.reminder.custom';
  static const String customReminderTitle = 'tasks.reminder.custom_title';
  static const String reminderBeforeSuffix = 'tasks.reminder.before_suffix';
  static const String reminderTime = 'tasks.reminder.time';
  static const String reminderUnit = 'tasks.reminder.unit';

  // Recurrence Types and Labels
  static const String recurrenceLabel = 'tasks.recurrence.label';
  static const String recurrenceNone = 'tasks.recurrence.none';
  static const String recurrenceDaily = 'tasks.recurrence.daily';
  static const String recurrenceHourly = 'tasks.recurrence.hourly';
  static const String recurrenceMinutely = 'tasks.recurrence.minutely';
  static const String recurrenceWeekly = 'tasks.recurrence.weekly';
  static const String recurrenceDaysOfWeek = 'tasks.recurrence.daysOfWeek';
  static const String recurrenceMonthly = 'tasks.recurrence.monthly';
  static const String recurrenceYearly = 'tasks.recurrence.yearly';
  static const String recurrenceCustom = 'tasks.recurrence.custom';
  static const String recurrenceIntervalLabel = 'tasks.recurrence.interval.label';
  static const String recurrenceIntervalPrefix = 'tasks.recurrence.interval.prefix';
  static const String recurrenceIntervalSuffixDays = 'tasks.recurrence.interval.suffix.days';
  static const String recurrenceIntervalSuffixHours = 'tasks.recurrence.interval.suffix.hours';
  static const String recurrenceIntervalSuffixMinutes = 'tasks.recurrence.interval.suffix.minutes';
  static const String recurrenceIntervalSuffixWeeks = 'tasks.recurrence.interval.suffix.weeks';
  static const String recurrenceIntervalSuffixMonths = 'tasks.recurrence.interval.suffix.months';
  static const String recurrenceIntervalSuffixYears = 'tasks.recurrence.interval.suffix.years';
  static const String recurrenceWeeksPlural = 'tasks.recurrence.weeks_plural';
  static const String recurrenceMonthsPlural = 'tasks.recurrence.months_plural';
  static const String recurrenceYearsPlural = 'tasks.recurrence.years_plural';
  static const String recurrenceWeekDaysLabel = 'tasks.recurrence.weekDays';
  static const String recurrenceRangeLabel = 'tasks.recurrence.range';
  static const String recurrenceStartLabel = 'tasks.recurrence.startDate';
  static const String recurrenceEndDateLabel = 'tasks.recurrence.endDate';
  static const String recurrenceCountLabel = 'tasks.recurrence.count';
  static const String selectDateHint = 'tasks.recurrence.selectDateHint';
  static const String enterCountHint = 'tasks.recurrence.enterCountHint';

  // Recurrence Day Suffixes
  static const String recurrenceDaySuffix = 'tasks.recurrence.daySuffix';
  static const String recurrenceWeekSuffix = 'tasks.recurrence.weekSuffix';
  static const String recurrenceMonthSuffix = 'tasks.recurrence.monthSuffix';
  static const String recurrenceYearSuffix = 'tasks.recurrence.yearSuffix';
  static const String recurrenceMonthlyPatternLabel = 'tasks.recurrence.monthly_pattern_label';
  static const String recurrenceAdvancedLabel = 'tasks.recurrence.advanced_label';
  static const String recurrenceRegenerateLabel = 'tasks.recurrence.regenerate_label';
  static const String recurrenceRegenerateDescription = 'tasks.recurrence.regenerate_description';
  static const String recurrenceOnSpecificDay = 'tasks.recurrence.on_specific_day';
  static const String recurrenceOnRelativeDay = 'tasks.recurrence.on_relative_day';
  static const String recurrenceOnThe = 'tasks.recurrence.on_the';
  static const String recurrenceWeekModifierFirst = 'tasks.recurrence.week_modifiers.first';
  static const String recurrenceWeekModifierSecond = 'tasks.recurrence.week_modifiers.second';
  static const String recurrenceWeekModifierThird = 'tasks.recurrence.week_modifiers.third';
  static const String recurrenceWeekModifierFourth = 'tasks.recurrence.week_modifiers.fourth';
  static const String recurrenceWeekModifierLast = 'tasks.recurrence.week_modifiers.last';
  // Recurrence Summary
  static const String on = 'tasks.recurrence.summary.on';
  static const String starts = 'tasks.recurrence.summary.starts';
  static const String endsOnDate = 'tasks.recurrence.summary.endsOnDate';
  static const String endsAfter = 'tasks.recurrence.summary.endsAfter';
  static const String everyDay = 'tasks.recurrence.summary.everyDay';
  static const String occurrences = 'tasks.recurrence.summary.occurrences';

  // Weekly Schedule (Per-day times for weekly recurrence)
  static const String recurrenceWeeklyScheduleLabel = 'tasks.recurrence.weekly_schedule.label';
  static const String recurrenceWeeklyScheduleDescription = 'tasks.recurrence.weekly_schedule.description';
  static const String recurrenceWeeklyScheduleHint = 'tasks.recurrence.weekly_schedule.hint';
  static const String recurrenceSelectTimeHint = 'tasks.recurrence.weekly_schedule.select_time';
  static const String recurrenceWeeklyScheduleAddTime = 'tasks.recurrence.weekly_schedule.add_time';

  // Recurrence End Options
  static const String recurrenceEndsLabel = 'tasks.recurrence.ends.label';
  static const String recurrenceEndsNever = 'tasks.recurrence.ends.never';
  static const String recurrenceEndsOnDate = 'tasks.recurrence.ends.onDate';
  static const String recurrenceEndsAfter = 'tasks.recurrence.ends.after';

  // Validation Messages
  static const String deadlineTimeInvalid = 'tasks.validation.deadline_time_invalid';
  static const String deadlineCannotBeBeforePlanned = 'tasks.validation.deadline_cannot_be_before_planned';

  // Helper Method for Reminder Types
  static String getReminderTypeKey(ReminderTime reminderTime) {
    // Get the enum value part after the dot: "ReminderTime.atTime" -> "atTime"
    final reminderTypeValue = reminderTime.toString().split('.').last;

    // Map the enum value to the corresponding translation key constant
    switch (reminderTypeValue) {
      case 'none':
        return reminderNone;
      case 'atTime':
        return reminderAtTime;
      case 'fiveMinutesBefore':
        return reminderFiveMinutesBefore;
      case 'fifteenMinutesBefore':
        return reminderFifteenMinutesBefore;
      case 'oneHourBefore':
        return reminderOneHourBefore;
      case 'oneDayBefore':
        return reminderOneDayBefore;
      case 'custom':
        return reminderCustom;
      default:
        return reminderNone; // Fallback to none as default
    }
  }

  // Tour translation keys
  static const String tourTaskManagementTitle = 'tasks.tour.task_management.title';
  static const String tourTaskManagementDescription = 'tasks.tour.task_management.description';
  static const String tourAddTasksTitle = 'tasks.tour.add_tasks.title';
  static const String tourAddTasksDescription = 'tasks.tour.add_tasks.description';
  static const String tourYourTasksTitle = 'tasks.tour.your_tasks.title';
  static const String tourYourTasksDescription = 'tasks.tour.your_tasks.description';
  static const String tourFilterSearchTitle = 'tasks.tour.filter_search.title';
  static const String tourFilterSearchDescription = 'tasks.tour.filter_search.description';

  // Marathon tour translation keys
  static const String tourMarathonAppUsageTitle = 'tasks.tour.marathon.app_usage.title';
  static const String tourMarathonAppUsageDescription = 'tasks.tour.marathon.app_usage.description';
  static const String tourMarathonUsageStatisticsTitle = 'tasks.tour.marathon.usage_statistics.title';
  static const String tourMarathonUsageStatisticsDescription = 'tasks.tour.marathon.usage_statistics.description';
  static const String tourMarathonFilterSortTitle = 'tasks.tour.marathon.filter_sort.title';
  static const String tourMarathonFilterSortDescription = 'tasks.tour.marathon.filter_sort.description';
  static const String tourMarathonTrackingSettingsTitle = 'tasks.tour.marathon.tracking_settings.title';
  static const String tourMarathonTrackingSettingsDescription = 'tasks.tour.marathon.tracking_settings.description';

  // Import
  static const String importTasksTitle = 'tasks.import.title';
  static const String importFormatLabel = 'tasks.import.format_label';
  static const String importFormatsGeneric = 'tasks.import.formats.generic';
  static const String importFormatsTodoist = 'tasks.import.formats.todoist';
  static const String importSelectFile = 'tasks.import.select_file';
  static const String importButton = 'tasks.import.button';
  static const String importSuccess = 'tasks.import.success';
  static const String importPartialSuccess = 'tasks.import.partial_success';
  static const String importError = 'tasks.import.error';
  static const String importNoTasks = 'tasks.import.no_tasks';
  static const String importGenericInfoTitle = 'tasks.import.generic_info_title';
  static const String importGenericInfoDescription = 'tasks.import.generic_info_description';
  static const String importTodoistInfoTitle = 'tasks.import.todoist_info_title';
  static const String importTodoistInfoDescription = 'tasks.import.todoist_info_description';

  // View Mode
  static const String viewModeListTooltip = 'tasks.view_mode.list_tooltip';
  static const String viewModeBoardTooltip = 'tasks.view_mode.board_tooltip';
  static const String viewModeCalendarTooltip = 'tasks.view_mode.calendar_tooltip';
  static const String boardCrossColumnMoveNotSupported = 'tasks.board.cross_column_move_not_supported';

  // Calendar - Unplanned Tasks Panel
  static const String unplannedTasksPanelTitle = 'tasks.calendar.unplanned_panel.title';
  static const String unplannedTasksPanelClose = 'tasks.calendar.unplanned_panel.close';
  static const String unplannedTasksPanelEmpty = 'tasks.calendar.unplanned_panel.empty';
  static const String unplannedTasksPanelOpen = 'tasks.calendar.unplanned_panel.open';
  static const String unplannedTasksPanelArmHint = 'tasks.calendar.unplanned_panel.arm_hint';
  static const String unplannedTasksPanelArmCancel = 'tasks.calendar.unplanned_panel.arm_cancel';
  static const String unplannedTasksPanelArmButton = 'tasks.calendar.unplanned_panel.arm_button';
  static const String calendarSubViewMonth = 'tasks.calendar.sub_view.month';
  static const String calendarSubViewWeek = 'tasks.calendar.sub_view.week';
  static const String calendarSubViewDay = 'tasks.calendar.sub_view.day';
  static const String calendarSubViewSchedule = 'tasks.calendar.sub_view.schedule';

  // Status management
  static const String statusBuiltInTodo = 'tasks.statuses.builtin.todo';
  static const String statusBuiltInDone = 'tasks.statuses.builtin.done';
  static const String statusBuiltInSection = 'tasks.statuses.builtin.section';
  static const String statusCustomSection = 'tasks.statuses.custom.section';
  static const String statusSettingsTitle = 'tasks.statuses.settings.title';
  static const String statusSettingsDescription = 'tasks.statuses.settings.description';
  static const String statusAddButton = 'tasks.statuses.add_button';
  static const String statusNameLabel = 'tasks.statuses.name_label';
  static const String statusNameHint = 'tasks.statuses.name_hint';
  static const String statusColorLabel = 'tasks.statuses.color_label';
  static const String statusDeleteConfirmTitle = 'tasks.statuses.delete_confirm.title';
  static const String statusDeleteConfirmMessage = 'tasks.statuses.delete_confirm.message';
  static const String statusNewDefaultName = 'tasks.statuses.new_default_name';
  static const String statusBuiltInTooltip = 'tasks.statuses.builtin.tooltip';
}
