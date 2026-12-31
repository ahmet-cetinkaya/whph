import 'package:drift/drift.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_cascade_service.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_table_policy.dart';

/// D5b Drift implementation: stamps `sync_state.cascade_cause_tbl_id/pk`
/// around the cascaded writes so trigger-captured tombstones carry the root
/// item as their cause (D1/T10 wire format `cause = (table name, pk)`).
class DriftSyncCascadeService implements ISyncCascadeService {
  final DatabaseConnectionUser _db;

  DriftSyncCascadeService(this._db);

  @override
  Future<T> withCause<T>(String causeTable, String causePk, Future<T> Function() operation) {
    final policy = syncTablePolicies.firstWhere(
      (p) => p.tableName == causeTable,
      orElse: () => throw ArgumentError('table "$causeTable" is not a synced table', 'causeTable'),
    );
    // One transaction: a delete cut short takes its cause back with its rows, and no other write sees the cause.
    return _db.transaction(() async {
      // Written first: after a read, a commit of another connection would make SQLite refuse this write.
      // Nested cascades keep the root cause: it is only set when none is active.
      final startsCascade = await _db.customUpdate(
            "UPDATE sync_state SET cascade_cause_tbl_id = ?, cascade_cause_pk = ? "
            "WHERE id = 'singleton' AND cascade_cause_pk IS NULL",
            variables: [Variable.withInt(policy.tblId), Variable.withString(causePk)],
          ) >
          0;
      if (!startsCascade) return operation();
      final result = await operation();
      await _clearCause();
      return result;
    });
  }

  /// Unreleased builds set the cause outside a transaction, so a kill in the middle of a delete left it behind.
  Future<void> clearLeftoverCause() async {
    if (!await _hasActiveCause()) return;
    Logger.warning('Clearing a delete cause left behind by an interrupted delete');
    await _clearCause();
  }

  Future<bool> _hasActiveCause() async {
    final row = await _db.customSelect("SELECT cascade_cause_pk AS pk FROM sync_state WHERE id = 'singleton'").get();
    return row.any((r) => r.data['pk'] != null);
  }

  Future<void> _clearCause() => _db.customStatement(
      "UPDATE sync_state SET cascade_cause_tbl_id = NULL, cascade_cause_pk = NULL WHERE id = 'singleton'");
}
