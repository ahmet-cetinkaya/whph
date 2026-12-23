import 'package:whph/core/domain/features/habits/habit_time_record.dart';
import 'package:whph/core/application/features/habits/services/habit_day_state_resolver.dart';
import 'package:whph/core/application/features/habits/services/i_habit_time_record_repository.dart';
import 'package:whph/core/application/shared/utils/sync_identity.dart';

/// Service for managing habit time records with hour-based bucketing (D12).
///
/// Each device owns one bucket per (habit, UTC hour, isEstimated), identified
/// by a deterministic id. Adds increment the own bucket; set-total is
/// day-level and covers both dimensions (see [setTotalDurationForHabitTimeRecord]).
class HabitTimeRecordService {
  /// Creates hour boundaries for the given date
  static (DateTime startOfHour, DateTime endOfHour) createHourBoundaries(DateTime targetDate) {
    final startOfHour = DateTime.utc(targetDate.year, targetDate.month, targetDate.day, targetDate.hour);
    final endOfHour = startOfHour.add(const Duration(hours: 1));
    return (startOfHour, endOfHour);
  }

  /// The id of this device's bucket for [habitId] at [targetDate]'s hour.
  static String bucketId({
    required String habitId,
    required DateTime targetDate,
    required String deviceId,
    required bool isEstimated,
  }) =>
      syncTimeBucketId(
        kind: timeBucketKindHabit,
        ownerId: habitId,
        at: targetDate,
        deviceId: deviceId,
        isEstimated: isEstimated,
      );

  /// D12: finds this device's bucket for the hour by its deterministic id.
  /// Legacy random-id buckets are never returned (another device's).
  static Future<HabitTimeRecord> findOrCreateHabitTimeRecord({
    required IHabitTimeRecordRepository repository,
    required String habitId,
    required DateTime targetDate,
    required String deviceId,
    required bool isEstimated,
    int initialDuration = 0,
  }) async {
    final id = bucketId(habitId: habitId, targetDate: targetDate, deviceId: deviceId, isEstimated: isEstimated);
    final existing = await repository.getById(id);
    if (existing != null && existing.deletedDate == null) {
      return existing;
    }
    final (startOfHour, _) = createHourBoundaries(targetDate);
    final record = HabitTimeRecord(
      id: id,
      createdDate: startOfHour,
      habitId: habitId,
      duration: initialDuration,
      occurredAt: targetDate,
      isEstimated: isEstimated,
    );
    await repository.upsertRevive(record);
    return record;
  }

  /// D12: adds duration to this device's hour bucket.
  static Future<HabitTimeRecord> addDurationToHabitTimeRecord({
    required IHabitTimeRecordRepository repository,
    required String habitId,
    required DateTime targetDate,
    required String deviceId,
    required int durationToAdd,
    bool isEstimated = false,
  }) async {
    final record = await findOrCreateHabitTimeRecord(
      repository: repository,
      habitId: habitId,
      targetDate: targetDate,
      deviceId: deviceId,
      isEstimated: isEstimated,
      initialDuration: 0,
    );

    final updatedRecord = HabitTimeRecord(
      id: record.id,
      createdDate: record.createdDate,
      habitId: record.habitId,
      duration: record.duration + durationToAdd,
      occurredAt: record.occurredAt,
      isEstimated: record.isEstimated,
    );

    await repository.update(updatedRecord);
    return updatedRecord;
  }

  /// D12: adds estimated duration to this device's hour bucket.
  static Future<HabitTimeRecord> addEstimatedDurationToHabitTimeRecord({
    required IHabitTimeRecordRepository repository,
    required String habitId,
    required DateTime targetDate,
    required String deviceId,
    required int estimatedDuration,
  }) async {
    return addDurationToHabitTimeRecord(
      repository: repository,
      habitId: habitId,
      targetDate: targetDate,
      deviceId: deviceId,
      durationToAdd: estimatedDuration,
      isEstimated: true,
    );
  }

  /// D12 day-level set-total, matching tasks: the habit's total for the local
  /// day of [targetDate] becomes [totalDuration]. The own non-estimated bucket
  /// at the target hour becomes `totalDuration − Σ(other devices' live
  /// buckets of the day)`, and this device's other buckets of the day are set
  /// to 0 (updated, not deleted). Completion estimates are part of the day
  /// total, so a logged total replaces the estimate instead of adding to it.
  static Future<HabitTimeRecord> setTotalDurationForHabitTimeRecord({
    required IHabitTimeRecordRepository repository,
    required String habitId,
    required DateTime targetDate,
    required String deviceId,
    required int totalDuration,
  }) async {
    final dayRange = HabitDayStateResolver.utcRangeFor(targetDate);
    final ownTargetId = bucketId(habitId: habitId, targetDate: targetDate, deviceId: deviceId, isEstimated: false);

    final dayRecords = await repository.getByHabitIdAndDateRange(habitId, dayRange.start, dayRange.end);
    var othersTotal = 0;
    for (final record in dayRecords) {
      if (record.id == ownTargetId || record.deletedDate != null) continue;
      if (!_isOwnBucket(record, deviceId)) {
        othersTotal += record.duration;
        continue;
      }
      if (record.duration != 0) await repository.update(_withDuration(record, 0));
    }

    final (startOfHour, _) = createHourBoundaries(targetDate);
    final record = HabitTimeRecord(
      id: ownTargetId,
      createdDate: startOfHour,
      habitId: habitId,
      duration: totalDuration - othersTotal,
      occurredAt: targetDate,
      isEstimated: false,
    );
    final existing = await repository.getById(ownTargetId);
    if (existing != null && existing.deletedDate == null) {
      await repository.update(record);
    } else {
      await repository.upsertRevive(record);
    }
    return record;
  }

  static bool _isOwnBucket(HabitTimeRecord record, String deviceId) =>
      record.id ==
      bucketId(
        habitId: record.habitId,
        targetDate: record.createdDate,
        deviceId: deviceId,
        isEstimated: record.isEstimated,
      );

  static HabitTimeRecord _withDuration(HabitTimeRecord record, int duration) => HabitTimeRecord(
        id: record.id,
        createdDate: record.createdDate,
        habitId: record.habitId,
        duration: duration,
        occurredAt: record.occurredAt,
        isEstimated: record.isEstimated,
      );
}
