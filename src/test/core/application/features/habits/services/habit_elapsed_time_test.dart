import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/habits/services/habit_record_operations_service.dart';
import 'package:whph/core/application/features/habits/services/habit_time_record_service.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_device_id_service.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/habits/habit_record_status.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_records_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habits_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';

const _habitId = 'habit-elapsed';
const _localDevice = 'local-device';
const _otherDevice = 'other-device';
const _estimatedMinutes = 30;
const _estimatedSeconds = _estimatedMinutes * 60;

final class _LocalDeviceIds extends Fake implements IDeviceIdService {
  @override
  Future<String> getDeviceId() async => _localDevice;
}

void main() {
  late AppDatabase database;
  late DriftHabitTimeRecordRepository timeRecords;
  late HabitRecordOperationsService operations;

  // Midday UTC keeps every timestamp on one local day in any test time zone.
  final morning = DateTime.utc(2026, 1, 12, 11, 15);
  final noon = DateTime.utc(2026, 1, 12, 12, 30);

  final habit = Habit(
    id: _habitId,
    createdDate: DateTime.utc(2026, 1, 1),
    name: 'Read',
    description: '',
    estimatedTime: _estimatedMinutes,
  );

  Future<void> logTime(DateTime at, int seconds, {String deviceId = _localDevice}) =>
      HabitTimeRecordService.addDurationToHabitTimeRecord(
        repository: timeRecords,
        habitId: _habitId,
        targetDate: at,
        deviceId: deviceId,
        durationToAdd: seconds,
      );

  Future<void> setTotal(DateTime at, int seconds) => HabitTimeRecordService.setTotalDurationForHabitTimeRecord(
        repository: timeRecords,
        habitId: _habitId,
        targetDate: at,
        deviceId: _localDevice,
        totalDuration: seconds,
      );

  Future<void> complete(DateTime at) =>
      operations.addTimeRecordIfComplete(habit, _habitId, at, HabitRecordStatus.complete);

  Future<int> elapsed() => timeRecords.getTotalDurationByHabitId(_habitId);

  setUp(() async {
    database = AppDatabase.forTesting();
    AppDatabase.setInstanceForTesting(database);
    timeRecords = DriftHabitTimeRecordRepository.withDatabase(database);
    operations = HabitRecordOperationsService(
      habitRecordRepository: DriftHabitRecordRepository.withDatabase(database),
      habitTimeRecordRepository: timeRecords,
      deviceIds: _LocalDeviceIds(),
    );
    await DriftHabitRepository.withDatabase(database).add(habit);
  });

  tearDown(() async {
    await database.close();
    AppDatabase.resetInstance();
  });

  group('completing a habit', () {
    test('adds the estimate when no time was logged that day', () async {
      await complete(noon);

      expect(await elapsed(), _estimatedSeconds);
    });

    test('keeps the logged time instead of adding the estimate', () async {
      await logTime(morning, 600);

      await complete(noon);

      expect(await elapsed(), 600);
    });
  });

  group('set total for day', () {
    test('replaces the completion estimate', () async {
      await complete(morning);

      await setTotal(noon, 300);

      expect(await elapsed(), 300);
    });

    test('replaces time logged earlier that day and stays put when repeated', () async {
      await logTime(morning, 600);

      await setTotal(noon, 300);
      expect(await elapsed(), 300);

      await setTotal(noon, 300);
      expect(await elapsed(), 300);
    });

    test('keeps the time another device logged that day in the total', () async {
      await logTime(morning, 1000, deviceId: _otherDevice);

      await setTotal(noon, 4000);

      expect(await elapsed(), 4000);
    });
  });
}
