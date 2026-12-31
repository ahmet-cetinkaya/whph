import 'package:whph/core/application/features/tasks/queries/get_task_trash_query.dart';
import 'package:whph/core/application/features/tasks/commands/restore_task_trash_entry_command.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_trash_repository.dart';
import 'package:whph/core/application/shared/services/abstraction/i_application_transaction_service.dart';
import 'package:whph/core/application/features/tasks/commands/undo_task_deletion_command.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_cascade_service.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_device_id_service.dart';
import 'package:whph/core/application/features/tasks/commands/add_task_tag_command.dart';
import 'package:whph/core/application/features/tasks/commands/add_task_time_record_command.dart';
import 'package:whph/core/application/features/tasks/commands/complete_task_command.dart';
import 'package:whph/core/application/features/tasks/commands/delete_task_command.dart';
import 'package:whph/core/application/features/tasks/commands/remove_task_tag_command.dart';
import 'package:whph/core/application/features/tasks/commands/save_task_command.dart';
import 'package:whph/core/application/features/tasks/commands/save_task_time_record_command.dart';
import 'package:whph/core/application/features/tasks/commands/save_task_status_command.dart';
import 'package:whph/core/application/features/tasks/commands/delete_task_status_command.dart';
import 'package:whph/core/application/features/tasks/commands/reorder_task_statuses_command.dart';
import 'package:whph/core/application/features/tasks/commands/update_task_order_command.dart';
import 'package:whph/core/application/features/tasks/commands/normalize_task_orders_command.dart';
import 'package:whph/core/application/features/tasks/commands/update_task_tags_order_command.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_task_tags_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_task_statuses_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_tasks_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_status_query.dart';
import 'package:whph/core/application/features/tasks/queries/get_total_duration_by_task_id_query.dart';
import 'package:whph/core/application/features/tasks/commands/import_tasks_command.dart';
import 'package:acore/acore.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_status_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_tag_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_time_record_repository.dart';
import 'package:whph/core/application/features/tags/services/abstraction/i_tag_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_recurrence_service.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_events.dart';
import 'package:whph/core/application/features/tasks/services/task_recurrence_service.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_reminder_calculation_service.dart';
import 'package:whph/core/application/features/tasks/services/reminder_calculation_service.dart';
import 'package:whph/core/application/features/settings/services/abstraction/i_setting_repository.dart';
import 'package:whph/presentation/ui/features/tasks/services/default_task_settings_service.dart';
import 'package:whph/presentation/ui/features/tasks/services/abstraction/i_default_task_settings_service.dart';

void registerTasksFeature(
  IContainer container,
  Mediator mediator,
  ITaskRepository taskRepository,
  ITaskStatusRepository taskStatusRepository,
  ITaskTagRepository taskTagRepository,
  ITaskTimeRecordRepository taskTimeRecordRepository,
  ITagRepository tagRepository,
  ISettingRepository settingRepository,
) {
  // Register the task recurrence service
  container.registerSingleton<ITaskRecurrenceService>(
    (container) => TaskRecurrenceService(
      container.resolve<ILogger>(),
      taskRepository,
    ),
  );

  // Register the reminder calculation service
  container.registerSingleton<IReminderCalculationService>(
    (container) => ReminderCalculationService(container.resolve<ITaskRecurrenceService>()),
  );

  // Register the default task settings service
  container.registerSingleton<IDefaultTaskSettingsService>(
    (container) => DefaultTaskSettingsService(
      mediator,
      container.resolve<ILogger>(),
    ),
  );

  // Register the CompleteTaskCommandHandler
  container.registerSingleton<CompleteTaskCommandHandler>(
    (container) => CompleteTaskCommandHandler(
      taskRepository,
      taskTimeRecordRepository,
      container.resolve<ITaskRecurrenceService>(),
      mediator,
      container.resolve<ITaskEvents>(),
      container.resolve<IDeviceIdService>(),
    ),
  );

  mediator
    ..registerHandler<CompleteTaskCommand, CompleteTaskCommandResponse, CompleteTaskCommandHandler>(
      () => container.resolve<CompleteTaskCommandHandler>(),
    )
    ..registerHandler<SaveTaskCommand, SaveTaskCommandResponse, SaveTaskCommandHandler>(
      () => SaveTaskCommandHandler(
        taskService: taskRepository,
        taskTagRepository: taskTagRepository,
        taskTimeRecordRepository: taskTimeRecordRepository,
        settingRepository: settingRepository,
        deviceIds: container.resolve<IDeviceIdService>(),
        taskEvents: container.resolve<ITaskEvents>(),
      ),
    )
    ..registerHandler<UndoTaskDeletionCommand, UndoTaskDeletionCommandResponse, UndoTaskDeletionCommandHandler>(
      () => UndoTaskDeletionCommandHandler(
        taskRepository: taskRepository,
        taskTagRepository: taskTagRepository,
        taskTimeRecordRepository: taskTimeRecordRepository,
        transactions: container.resolve<IApplicationTransactionService>(),
        taskEvents: container.resolve<ITaskEvents>(),
      ),
    )
    ..registerHandler<GetTaskTrashQuery, GetTaskTrashQueryResponse, GetTaskTrashQueryHandler>(
      () => GetTaskTrashQueryHandler(trashRepository: container.resolve<ITaskTrashRepository>()),
    )
    ..registerHandler<RestoreTaskTrashEntryCommand, RestoreTaskTrashEntryCommandResponse,
        RestoreTaskTrashEntryCommandHandler>(
      () => RestoreTaskTrashEntryCommandHandler(
        trashRepository: container.resolve<ITaskTrashRepository>(),
        undoHandler: UndoTaskDeletionCommandHandler(
          taskRepository: taskRepository,
          taskTagRepository: taskTagRepository,
          taskTimeRecordRepository: taskTimeRecordRepository,
          transactions: container.resolve<IApplicationTransactionService>(),
          taskEvents: container.resolve<ITaskEvents>(),
        ),
      ),
    )
    ..registerHandler<DeleteTaskCommand, DeleteTaskCommandResponse, DeleteTaskCommandHandler>(
      () => DeleteTaskCommandHandler(
        taskRepository: taskRepository,
        taskTagRepository: taskTagRepository,
        taskTimeRecordRepository: taskTimeRecordRepository,
        taskEvents: container.resolve<ITaskEvents>(),
        syncCascadeService: container.resolve<ISyncCascadeService>(),
      ),
    )
    ..registerHandler<GetListTasksQuery, GetListTasksQueryResponse, GetListTasksQueryHandler>(
      () => GetListTasksQueryHandler(
        taskRepository: taskRepository,
        taskStatusRepository: taskStatusRepository,
      ),
    )
    ..registerHandler<GetTaskQuery, GetTaskQueryResponse, GetTaskQueryHandler>(
      () => GetTaskQueryHandler(
        taskRepository: taskRepository,
        taskTimeRecordRepository: taskTimeRecordRepository,
        taskStatusRepository: taskStatusRepository,
      ),
    )
    ..registerHandler<AddTaskTagCommand, AddTaskTagCommandResponse, AddTaskTagCommandHandler>(
      () => AddTaskTagCommandHandler(taskTagRepository: taskTagRepository),
    )
    ..registerHandler<RemoveTaskTagCommand, RemoveTaskTagCommandResponse, RemoveTaskTagCommandHandler>(
      () => RemoveTaskTagCommandHandler(taskTagRepository: taskTagRepository),
    )
    ..registerHandler<GetListTaskTagsQuery, GetListTaskTagsQueryResponse, GetListTaskTagsQueryHandler>(
      () => GetListTaskTagsQueryHandler(
        tagRepository: tagRepository,
        taskTagRepository: taskTagRepository,
      ),
    )
    ..registerHandler<SaveTaskTimeRecordCommand, SaveTaskTimeRecordCommandResponse, SaveTaskTimeRecordCommandHandler>(
      () => SaveTaskTimeRecordCommandHandler(
        taskTimeRecordRepository: taskTimeRecordRepository,
        deviceIds: container.resolve<IDeviceIdService>(),
        taskEvents: container.resolve<ITaskEvents>(),
      ),
    )
    ..registerHandler<UpdateTaskOrderCommand, UpdateTaskOrderResponse, UpdateTaskOrderCommandHandler>(
      () => UpdateTaskOrderCommandHandler(taskRepository),
    )
    ..registerHandler<NormalizeTaskOrdersCommand, NormalizeTaskOrdersResponse, NormalizeTaskOrdersCommandHandler>(
      () => NormalizeTaskOrdersCommandHandler(taskRepository),
    )
    ..registerHandler<UpdateTaskTagsOrderCommand, void, UpdateTaskTagsOrderCommandHandler>(
      () => UpdateTaskTagsOrderCommandHandler(taskTagRepository: taskTagRepository),
    )
    ..registerHandler<AddTaskTimeRecordCommand, AddTaskTimeRecordCommandResponse, AddTaskTimeRecordCommandHandler>(
      () => AddTaskTimeRecordCommandHandler(
        taskTimeRecordRepository: taskTimeRecordRepository,
        deviceIds: container.resolve<IDeviceIdService>(),
        taskEvents: container.resolve<ITaskEvents>(),
      ),
    )
    ..registerHandler<GetTotalDurationByTaskIdQuery, GetTotalDurationByTaskIdQueryResponse,
        GetTotalDurationByTaskIdQueryHandler>(
      () => GetTotalDurationByTaskIdQueryHandler(taskTimeRecordRepository: taskTimeRecordRepository),
    )
    ..registerHandler<ImportTasksCommand, ImportTasksCommandResponse, ImportTasksCommandHandler>(
      () => ImportTasksCommandHandler(mediator),
    )
    ..registerHandler<SaveTaskStatusCommand, SaveTaskStatusCommandResponse, SaveTaskStatusCommandHandler>(
      () => SaveTaskStatusCommandHandler(taskStatusRepository: taskStatusRepository),
    )
    ..registerHandler<DeleteTaskStatusCommand, DeleteTaskStatusCommandResponse, DeleteTaskStatusCommandHandler>(
      () => DeleteTaskStatusCommandHandler(
        taskStatusRepository: taskStatusRepository,
        taskRepository: taskRepository,
      ),
    )
    ..registerHandler<ReorderTaskStatusesCommand, ReorderTaskStatusesCommandResponse,
        ReorderTaskStatusesCommandHandler>(
      () => ReorderTaskStatusesCommandHandler(taskStatusRepository: taskStatusRepository),
    )
    ..registerHandler<GetListTaskStatusesQuery, GetListTaskStatusesQueryResponse, GetListTaskStatusesQueryHandler>(
      () => GetListTaskStatusesQueryHandler(taskStatusRepository: taskStatusRepository),
    )
    ..registerHandler<GetTaskStatusQuery, GetTaskStatusQueryResponse, GetTaskStatusQueryHandler>(
      () => GetTaskStatusQueryHandler(taskStatusRepository: taskStatusRepository),
    );
}
