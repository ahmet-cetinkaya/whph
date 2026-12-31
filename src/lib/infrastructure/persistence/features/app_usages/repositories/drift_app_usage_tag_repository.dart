import 'package:whph/core/application/features/tags/constants/tag_query_conditions.dart';
import 'package:drift/drift.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/i_app_usage_tag_repository.dart';
import 'package:whph/core/application/features/tags/models/tag_time_category.dart';
import 'package:acore/acore.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_tag.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/infrastructure/persistence/shared/repositories/drift/drift_base_repository.dart';
import 'package:whph/core/application/features/tags/models/tag_time_data.dart';
import 'package:whph/infrastructure/persistence/shared/utils/persistence_utils.dart';

@UseRowClass(AppUsageTag)
class AppUsageTagTable extends Table {
  TextColumn get id => text()();
  DateTimeColumn get createdDate => dateTime()();
  DateTimeColumn get modifiedDate => dateTime().nullable()();
  DateTimeColumn get deletedDate => dateTime().nullable()();
  TextColumn get appUsageId => text()();
  TextColumn get tagId => text()();
  IntColumn get tagOrder => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

class DriftAppUsageTagRepository extends DriftBaseRepository<AppUsageTag, String, AppUsageTagTable>
    implements IAppUsageTagRepository {
  DriftAppUsageTagRepository() : super(AppDatabase.instance(), AppDatabase.instance().appUsageTagTable);

  DriftAppUsageTagRepository.withDatabase(AppDatabase db) : super(db, db.appUsageTagTable);

  @override
  Expression<String> getPrimaryKey(AppUsageTagTable t) {
    return t.id;
  }

  @override
  Insertable<AppUsageTag> toCompanion(AppUsageTag entity) {
    return AppUsageTagTableCompanion.insert(
      id: entity.id,
      createdDate: entity.createdDate,
      modifiedDate: Value(entity.modifiedDate),
      deletedDate: Value(entity.deletedDate),
      appUsageId: entity.appUsageId,
      tagId: entity.tagId,
      tagOrder: Value(entity.tagOrder),
    );
  }

  @override
  Future<PaginatedList<AppUsageTag>> getListByAppUsageId(String appUsageId, int pageIndex, int pageSize) async {
    final query = database.select(table)
      ..where((t) => t.appUsageId.equals(appUsageId) & t.deletedDate.isNull())
      ..where((t) => CustomExpression<bool>(liveTagCondition()))
      ..orderBy([(t) => OrderingTerm(expression: t.tagOrder)])
      ..limit(pageSize, offset: pageIndex * pageSize);
    final result = await query.get();

    final count = await ((database.customSelect(
      "SELECT COUNT(*) AS count FROM ${table.actualTableName} WHERE app_usage_id = ? AND deleted_date IS NULL "
      "AND ${liveTagCondition()}",
      variables: [Variable<String>(appUsageId)],
      readsFrom: {table},
    )).getSingleOrNull());
    final totalCount = count?.data['count'] as int? ?? 0;

    return PaginatedList(
      items: result,
      pageIndex: pageIndex,
      pageSize: pageSize,
      totalItemCount: totalCount,
    );
  }

  @override
  Future<bool> anyByAppUsageIdAndTagId(String appUsageId, String tagId) async {
    final query = database.select(table)
      ..where((t) => t.appUsageId.equals(appUsageId) & t.tagId.equals(tagId) & t.deletedDate.isNull());
    final result = await query.get();

    return result.isNotEmpty;
  }

  @override
  Future<List<TagTimeData>> getTopTagsByDuration(
    DateTime startDate,
    DateTime endDate, {
    int? limit,
    List<String>? filterByTags,
    bool filterByIsArchived = false,
  }) async {
    final query = database.customSelect(
      '''
      WITH duration_calc AS (
        SELECT
          t.id as tag_id,
          t.name as tag_name,
          t.color as tag_color,
          COALESCE((
            SELECT TOTAL(clamped) FROM (
              SELECT MAX(TOTAL(aur.duration), 0) as clamped
              FROM app_usage_tag_table aut
              JOIN app_usage_time_record_table aur ON aur.app_usage_id = aut.app_usage_id
              WHERE aut.tag_id = t.id
              AND aut.deleted_date IS NULL
              AND aur.usage_date BETWEEN ? AND ?
              AND aur.deleted_date IS NULL
              GROUP BY aur.app_usage_id, (CAST(aur.usage_date AS INTEGER) / 3600)
            )
          ), 0) as total_duration
        FROM tag_table t
        WHERE t.deleted_date IS NULL
        ${filterByTags != null && filterByTags.isNotEmpty ? 'AND t.id IN (${filterByTags.map((_) => '?').join(',')})' : ''}
        ${filterByIsArchived ? 'AND t.is_archived = 1' : 'AND (t.is_archived = 0 OR t.is_archived IS NULL)'}
      )
      SELECT *
      FROM duration_calc
      WHERE total_duration > 0
      ORDER BY total_duration DESC
      ${limit != null ? 'LIMIT ?' : ''}
      ''',
      variables: [
        Variable<DateTime>(startDate),
        Variable<DateTime>(endDate),
        if (filterByTags != null && filterByTags.isNotEmpty) ...filterByTags.map((id) => Variable<String>(id)),
        if (limit != null) Variable<int>(limit),
      ],
      readsFrom: {
        database.tagTable,
        database.appUsageTagTable,
        database.appUsageTimeRecordTable,
      },
    );

    final results = await query.get();
    return results
        .map((row) => TagTimeData(
              tagId: row.read<String>('tag_id'),
              tagName: row.read<String>('tag_name'),
              duration: parseDurationAggregate(row.data['total_duration']),
              category: TagTimeCategory.appUsage,
              tagColor: row.read<String?>('tag_color'),
            ))
        .toList();
  }

  @override
  Future<void> updateTagOrders(String appUsageId, Map<String, int> tagOrders) async {
    await database.batch((batch) {
      for (final entry in tagOrders.entries) {
        batch.update(
          table,
          AppUsageTagTableCompanion(tagOrder: Value(entry.value)),
          where: (t) => t.appUsageId.equals(appUsageId) & t.tagId.equals(entry.key),
        );
      }
    });
  }
}
