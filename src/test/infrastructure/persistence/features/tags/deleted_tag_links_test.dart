import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/app_usages/commands/delete_app_usage_command.dart';
import 'package:whph/core/application/features/app_usages/queries/get_list_app_usage_tag_rules_query.dart';
import 'package:whph/core/application/features/app_usages/queries/get_list_app_usage_tags_query.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/base_app_usage_service.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/i_app_usage_filter_service.dart';
import 'package:whph/core/application/features/habits/queries/get_list_habit_tags_query.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_device_id_service.dart';
import 'package:whph/core/application/features/tags/queries/get_list_tag_tags_query.dart';
import 'package:whph/core/application/shared/services/abstraction/i_application_transaction_service.dart';
import 'package:whph/core/domain/features/app_usages/app_usage.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_tag.dart';
import 'package:whph/core/domain/features/app_usages/app_usage_tag_rule.dart';
import 'package:whph/core/domain/features/habits/habit_tag.dart';
import 'package:whph/core/domain/features/tags/tag.dart';
import 'package:whph/core/domain/features/tags/tag_tag.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_tag_rule_repository.dart';
import 'package:whph/infrastructure/persistence/features/app_usages/repositories/drift_app_usage_time_record_repository.dart';
import 'package:whph/infrastructure/persistence/features/habits/repositories/drift_habit_tags_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_repository.dart';
import 'package:whph/infrastructure/persistence/features/tags/repositories/drift_tag_tag_repository.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/drift_app_context.dart';
import 'package:whph/infrastructure/persistence/shared/contexts/drift/sync/sync_cascade_service.dart';

/// Links and rules can outlive their tag: a paired device adds one while the tag is deleted here, and tag rules are
/// not removed with their tag.
void main() {
  late AppDatabase database;
  late DriftTagRepository tags;
  final created = DateTime.utc(2026);

  setUp(() async {
    database = AppDatabase.forTesting();
    tags = DriftTagRepository.withDatabase(database);
    await tags.add(Tag(id: 'kept', createdDate: created, name: 'Kept'));
    await tags.add(Tag(id: 'gone', createdDate: created, name: 'Gone'));
    await tags.delete((await tags.getById('gone'))!);
  });

  tearDown(() => database.close());

  Future<void> addRule(String tagId) => DriftAppUsageTagRuleRepository.withDatabase(database)
      .add(AppUsageTagRule(id: 'rule-$tagId', createdDate: created, pattern: 'editor', tagId: tagId));

  Future<GetListAppUsageTagsQueryResponse> usageTags(String appUsageId) => GetListAppUsageTagsQueryHandler(
          tagRepository: tags, appUsageTagRepository: DriftAppUsageTagRepository.withDatabase(database))
      .call(GetListAppUsageTagsQuery(appUsageId: appUsageId, pageIndex: 0, pageSize: 100));

  test('a habit is shown without a deleted tag', () async {
    final habitTags = DriftHabitTagRepository.withDatabase(database);
    for (final tagId in ['kept', 'gone']) {
      await habitTags.add(HabitTag(id: 'link-$tagId', createdDate: created, habitId: 'habit', tagId: tagId));
    }

    final shown = await GetListHabitTagsQueryHandler(tagRepository: tags, habitTagRepository: habitTags)
        .call(GetListHabitTagsQuery(habitId: 'habit', pageIndex: 0, pageSize: 100));

    expect(shown.items.map((item) => item.tagId), ['kept']);
    expect(shown.totalItemCount, 1);
  });

  test('an app is shown without a deleted tag', () async {
    final links = DriftAppUsageTagRepository.withDatabase(database);
    for (final tagId in ['kept', 'gone']) {
      await links.add(AppUsageTag(id: 'link-$tagId', createdDate: created, appUsageId: 'app', tagId: tagId));
    }

    final shown = await usageTags('app');

    expect(shown.items.map((item) => item.tagId), ['kept']);
    expect(shown.totalItemCount, 1);
  });

  test('deleting an app removes its links, also the one to a deleted tag', () async {
    final apps = DriftAppUsageRepository.withDatabase(database);
    final links = DriftAppUsageTagRepository.withDatabase(database);
    await apps.add(AppUsage(id: 'app', createdDate: created, name: 'editor'));
    for (final tagId in ['kept', 'gone']) {
      await links.add(AppUsageTag(id: 'link-$tagId', createdDate: created, appUsageId: 'app', tagId: tagId));
    }

    await DeleteAppUsageCommandHandler(
      appUsageRepository: apps,
      appUsageTagRepository: links,
      appUsageTimeRecordRepository: DriftAppUsageTimeRecordRepository.withDatabase(database),
      syncCascadeService: DriftSyncCascadeService(database),
    ).call(DeleteAppUsageCommand(id: 'app'));

    final live = await database.customSelect('SELECT id FROM app_usage_tag_table WHERE deleted_date IS NULL').get();
    expect(live, isEmpty);
  });

  test('the tag rules are listed without those of a deleted tag', () async {
    await addRule('kept');
    await addRule('gone');

    final shown = await GetListAppUsageTagRulesQueryHandler(
            appUsageRulesRepository: DriftAppUsageTagRuleRepository.withDatabase(database), tagRepository: tags)
        .call(GetListAppUsageTagRulesQuery(pageIndex: 0, pageSize: 100));

    expect(shown.items.map((item) => item.tagId), ['kept']);
    expect(shown.totalItemCount, 1);
  });

  test('the tag rules can be filtered by tag', () async {
    await addRule('kept');

    final shown = await GetListAppUsageTagRulesQueryHandler(
            appUsageRulesRepository: DriftAppUsageTagRuleRepository.withDatabase(database), tagRepository: tags)
        .call(GetListAppUsageTagRulesQuery(pageIndex: 0, pageSize: 100, filterByTags: ['kept']));

    expect(shown.items.map((item) => item.tagId), ['kept']);
  });

  test('a tag is shown without a deleted related tag', () async {
    final links = DriftTagTagRepository.withDatabase(database);
    await tags.add(Tag(id: 'main', createdDate: created, name: 'Main'));
    for (final tagId in ['kept', 'gone']) {
      await links.add(TagTag(id: 'link-$tagId', createdDate: created, primaryTagId: 'main', secondaryTagId: tagId));
    }

    final shown = await GetListTagTagsQueryHandler(tagRepository: tags, tagTagRepository: links)
        .call(GetListTagTagsQuery(primaryTagId: 'main', pageIndex: 0, pageSize: 100));

    expect(shown.items.map((item) => item.secondaryTagId), ['kept']);
    expect(shown.totalItemCount, 1);
  });

  test('tracking an app applies no rule of a deleted tag', () async {
    await addRule('kept');
    await addRule('gone');
    final service = _TrackingService(database);

    await service.track('editor');

    final links = await database.customSelect('SELECT tag_id FROM app_usage_tag_table').get();
    expect(links.map((row) => row.read<String>('tag_id')), ['kept']);
  });
}

class _TrackingService extends BaseAppUsageService {
  _TrackingService(AppDatabase database)
      : super(
          DriftAppUsageRepository.withDatabase(database),
          DriftAppUsageTimeRecordRepository.withDatabase(database),
          DriftAppUsageTagRuleRepository.withDatabase(database),
          DriftAppUsageTagRepository.withDatabase(database),
          _NothingExcluded(),
          _OneDevice(),
        );

  @override
  Future<void> startTracking({ApplicationMutationGuard? authorizeCommit}) async {}

  Future<void> track(String appName) => saveTimeRecord(appName, 60);
}

class _NothingExcluded extends Fake implements IAppUsageFilterService {
  @override
  Future<bool> shouldExcludeApp(String appName) async => false;
}

class _OneDevice extends Fake implements IDeviceIdService {
  @override
  Future<String> getDeviceId() async => 'device';
}
