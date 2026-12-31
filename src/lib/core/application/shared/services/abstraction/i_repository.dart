import 'package:whph/core/application/features/sync/models/paginated_sync_data.dart';
import 'package:acore/acore.dart' as acore;

abstract class IRepository<T extends acore.BaseEntity<TId>, TId> extends acore.IRepository<T, TId> {
  Future<PaginatedSyncData<T>> getPaginatedSyncData(
    DateTime lastSyncDate, {
    int pageIndex = 0,
    int pageSize = 200,
    String? entityType,
  });
  Future<void> hardDeleteSoftDeleted(DateTime beforeDate);
  Future<void> truncate();

  /// Updates multiple entities in a single batch operation.
  /// This is more efficient than calling update() multiple times.
  Future<void> updateMultiple(List<T> items);

  /// [updateMultiple] for new list positions only: the items keep their modification date, so that a sync does
  /// not let this device's copy of their other fields win over a newer edit made elsewhere.
  Future<void> updatePositions(List<T> items);
}
