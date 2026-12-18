import 'package:whph/core/application/features/habits/services/habit_day_state_resolver.dart';
import 'package:whph/core/application/features/habits/services/habit_time_record_service.dart';
import 'package:whph/core/application/features/habits/services/i_habit_record_repository.dart';
import 'package:whph/core/application/features/habits/services/i_habit_time_record_repository.dart';
import 'package:whph/core/application/shared/utils/key_helper.dart';
import 'package:whph/core/application/shared/utils/sync_identity.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_device_id_service.dart';
import 'package:whph/core/domain/features/habits/habit.dart';
import 'package:whph/core/domain/features/habits/habit_record.dart';
import 'package:whph/core/domain/features/habits/habit_record_status.dart';

class HabitRecordOperationsService {
  final IHabitRecordRepository _habitRecordRepository;
  final IHabitTimeRecordRepository _habitTimeRecordRepository;
  final IDeviceIdService _deviceIds;

  HabitRecordOperationsService({
    required IHabitRecordRepository habitRecordRepository,
    required IHabitTimeRecordRepository habitTimeRecordRepository,
    required IDeviceIdService deviceIds,
  })  : _habitRecordRepository = habitRecordRepository,
        _habitTimeRecordRepository = habitTimeRecordRepository,
        _deviceIds = deviceIds;

  /// D5c: when the habit's effective `dailyTarget == 1` at creation the
  /// record id is deterministic (`habitId` + local day of `occurredAt`) and
  /// the row upserts/revives; otherwise records keep random ids.
  Future<void> addHabitRecord(
    String habitId,
    DateTime occurredAt,
    HabitRecordStatus status,
    DateTime createdDate, {
    bool deterministic = false,
  }) async {
    final id = deterministic
        ? syncIdentityId(identityKindHabitRecord, [
            habitId,
            occurredAt.toLocal().toIso8601String().substring(0, 10),
          ])
        : KeyHelper.generateStringId();
    final habitRecord = HabitRecord(
      id: id,
      createdDate: createdDate,
      habitId: habitId,
      occurredAt: occurredAt,
      status: status,
    );
    if (deterministic) {
      await _habitRecordRepository.upsertRevive(habitRecord);
    } else {
      await _habitRecordRepository.add(habitRecord);
    }
  }

  Future<void> toggleBadHabitMarker(
    String habitId,
    DateTime occurredAt,
    Iterable<HabitRecord> dayRecords,
  ) async {
    final notDoneRecords = dayRecords.where((record) => record.status == HabitRecordStatus.notDone).toList();
    if (notDoneRecords.isEmpty) {
      await addHabitRecord(habitId, occurredAt, HabitRecordStatus.notDone, DateTime.now().toUtc());
      return;
    }

    for (final record in notDoneRecords) {
      await _habitRecordRepository.delete(record);
    }
  }

  Future<void> ensureBadHabitMarker(
    String habitId,
    DateTime occurredAt,
    Iterable<HabitRecord> dayRecords,
  ) async {
    final notDoneRecords = dayRecords.where((record) => record.status == HabitRecordStatus.notDone).toList();
    if (notDoneRecords.isEmpty) {
      await addHabitRecord(habitId, occurredAt, HabitRecordStatus.notDone, DateTime.now().toUtc());
      return;
    }

    for (final duplicate in notDoneRecords.skip(1)) {
      await _habitRecordRepository.delete(duplicate);
    }
  }

  Future<void> addTimeRecordIfComplete(
    Habit habit,
    String habitId,
    DateTime occurredAt,
    HabitRecordStatus status,
  ) async {
    if (status != HabitRecordStatus.complete || (habit.estimatedTime ?? 0) <= 0) return;
    // The estimate stands in for unlogged time only, as it does for tasks.
    if (await _hasLoggedTimeOnDay(habitId, occurredAt)) return;

    await HabitTimeRecordService.addEstimatedDurationToHabitTimeRecord(
      repository: _habitTimeRecordRepository,
      habitId: habitId,
      targetDate: occurredAt,
      deviceId: await _deviceIds.getDeviceId(),
      estimatedDuration: (habit.estimatedTime! * 60).toInt(),
    );
  }

  Future<bool> _hasLoggedTimeOnDay(String habitId, DateTime occurredAt) async {
    final dayRange = HabitDayStateResolver.utcRangeFor(occurredAt);
    final dayRecords = await _habitTimeRecordRepository.getByHabitIdAndDateRange(habitId, dayRange.start, dayRange.end);
    return dayRecords.any((record) => !record.isEstimated && record.deletedDate == null && record.duration > 0);
  }

  Future<void> clearAllRecordsForDay(
    String habitId,
    DateTime startOfDay,
    DateTime endOfDay,
    List<HabitRecord> recordsToDelete,
  ) async {
    for (final habitRecord in recordsToDelete) {
      await _habitRecordRepository.delete(habitRecord);
    }

    final timeRecords = await _habitTimeRecordRepository.getByHabitIdAndDateRange(
      habitId,
      startOfDay,
      endOfDay,
    );
    for (final timeRecord in timeRecords.where((record) => record.isEstimated)) {
      await _habitTimeRecordRepository.delete(timeRecord);
    }
  }
}
