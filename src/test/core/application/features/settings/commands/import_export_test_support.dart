import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/habits/commands/normalize_habit_orders_command.dart';
import 'package:whph/core/application/features/notes/commands/normalize_note_orders_command.dart';
import 'package:whph/core/application/features/settings/commands/export_data_command.dart';
import 'package:whph/core/application/features/settings/commands/import_data_command.dart';
import 'package:whph/core/application/features/settings/services/import_data_migration_service.dart';
import 'package:whph/core/application/features/tasks/commands/normalize_task_orders_command.dart';
import 'package:whph/core/application/shared/services/compression_service.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_ignore_rule_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_tag_rule_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_records_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_tags_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_repository.dart';
import 'package:whph/infrastructure/persistence/features/notes/repositories/drift_note_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/settings/repositories/drift_settings_repository.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_device_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_status_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/drift_task_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/tasks/repositories/task_repository/drift_task_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';

/// Written by the released 0.24.4 Android build from hand-entered test data.
const backup024Path = 'test/fixtures/import/whph_0_24_4_backup.whph';

Uint8List readBackup024() => File(backup024Path).readAsBytesSync();

/// Makes a fresh in-memory database the one every Drift repository works on.
AppDatabase openEmptyDatabase() {
  final database = AppDatabase.forTesting();
  AppDatabase.setInstanceForTesting(database);
  addTearDown(database.close);
  return database;
}

Future<Uint8List> exportBackup() async {
  final handler = ExportDataCommandHandler(
    appUsageRepository: DriftAppUsageRepository(),
    appUsageTagRepository: DriftAppUsageTagRepository(),
    appUsageTimeRecordRepository: DriftAppUsageTimeRecordRepository(),
    appUsageTagRuleRepository: DriftAppUsageTagRuleRepository(),
    habitRepository: DriftHabitRepository(),
    habitRecordRepository: DriftHabitRecordRepository(),
    habitTimeRecordRepository: DriftHabitTimeRecordRepository(),
    habitTagRepository: DriftHabitTagRepository(),
    tagRepository: DriftTagRepository(),
    tagTagRepository: DriftTagTagRepository(),
    taskRepository: DriftTaskRepository(),
    taskStatusRepository: DriftTaskStatusRepository(),
    taskTagRepository: DriftTaskTagRepository(),
    taskTimeRecordRepository: DriftTaskTimeRecordRepository(),
    settingRepository: DriftSettingRepository(),
    appUsageIgnoreRuleRepository: DriftAppUsageIgnoreRuleRepository(),
    noteRepository: DriftNoteRepository(),
    noteTagRepository: DriftNoteTagRepository(),
    compressionService: CompressionService(),
  );
  final response = await handler.call(ExportDataCommand(ExportDataFileOptions.backup));
  return Uint8List.fromList(response.fileContent as List<int>);
}

Future<void> importBackup(Uint8List backup, ImportStrategy strategy) async {
  final habitRepository = DriftHabitRepository();
  final taskRepository = DriftTaskRepository();
  final noteRepository = DriftNoteRepository();
  final mediator = Mediator(Pipeline())
    ..registerHandler<NormalizeHabitOrdersCommand, NormalizeHabitOrdersResponse, NormalizeHabitOrdersCommandHandler>(
      () => NormalizeHabitOrdersCommandHandler(habitRepository),
    )
    ..registerHandler<NormalizeTaskOrdersCommand, NormalizeTaskOrdersResponse, NormalizeTaskOrdersCommandHandler>(
      () => NormalizeTaskOrdersCommandHandler(taskRepository),
    )
    ..registerHandler<NormalizeNoteOrdersCommand, NormalizeNoteOrdersResponse, NormalizeNoteOrdersCommandHandler>(
      () => NormalizeNoteOrdersCommandHandler(noteRepository),
    );

  final handler = ImportDataCommandHandler(
    appUsageRepository: DriftAppUsageRepository(),
    appUsageTagRepository: DriftAppUsageTagRepository(),
    appUsageTimeRecordRepository: DriftAppUsageTimeRecordRepository(),
    appUsageTagRuleRepository: DriftAppUsageTagRuleRepository(),
    habitRepository: habitRepository,
    habitRecordRepository: DriftHabitRecordRepository(),
    habitTagRepository: DriftHabitTagRepository(),
    habitTimeRecordRepository: DriftHabitTimeRecordRepository(),
    tagRepository: DriftTagRepository(),
    tagTagRepository: DriftTagTagRepository(),
    taskRepository: taskRepository,
    taskStatusRepository: DriftTaskStatusRepository(),
    taskTagRepository: DriftTaskTagRepository(),
    taskTimeRecordRepository: DriftTaskTimeRecordRepository(),
    settingRepository: DriftSettingRepository(),
    syncDeviceRepository: DriftSyncDeviceRepository(),
    appUsageIgnoreRuleRepository: DriftAppUsageIgnoreRuleRepository(),
    noteRepository: noteRepository,
    noteTagRepository: DriftNoteTagRepository(),
    migrationService: ImportDataMigrationService(),
    compressionService: CompressionService(),
    mediator: mediator,
  );
  await handler.call(ImportDataCommand(backup, strategy));
}

/// The item lists of a backup by kind, each keyed by item id.
Future<Map<String, Map<String, Map<String, dynamic>>>> readItems(Uint8List backup) async {
  final data = json.decode(await CompressionService().extractFromWhphFile(backup)) as Map<String, dynamic>;
  return {
    for (final entry in data.entries)
      if (entry.value is List)
        entry.key: {
          for (final item in (entry.value as List).cast<Map<String, dynamic>>()) item['id'] as String: item,
        },
  };
}

DateTime? momentOf(Object? exportedDate) =>
    exportedDate == null ? null : DateTime.parse(exportedDate as String).toUtc();
