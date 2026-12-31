import 'package:acore/acore.dart' as acore;

abstract class IRepository<T extends acore.BaseEntity<TId>, TId> extends acore.IRepository<T, TId> {
  Future<void> hardDeleteSoftDeleted(DateTime beforeDate);
  Future<void> truncate();

  /// [add] for a row from a backup: its dates are stored as they are, where [add] sets the creation date to now.
  Future<void> addKeepingDates(T item);

  /// Updates multiple entities in a single batch operation.
  /// This is more efficient than calling update() multiple times.
  Future<void> updateMultiple(List<T> items);

  /// [updateMultiple] for new list positions only: the items keep their modification date, so that a sync does
  /// not let this device's copy of their other fields win over a newer edit made elsewhere.
  Future<void> updatePositions(List<T> items);

  /// D5: insert-or-revive for deterministic-id creations. A soft-deleted row
  /// with the same id is revived (`deleted_date = NULL`) and its synced
  /// columns refreshed, so the capture trigger writes a `~` revival cell.
  Future<void> upsertRevive(T item);
}
