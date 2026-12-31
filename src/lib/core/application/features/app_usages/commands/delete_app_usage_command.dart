import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_cascade_service.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/i_app_usage_repository.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/i_app_usage_tag_repository.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/i_app_usage_time_record_repository.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/i_app_usage_events.dart';
import 'package:acore/acore.dart';
import 'package:whph/core/domain/features/app_usages/app_usage.dart';
import 'package:whph/core/application/features/app_usages/constants/app_usage_translation_keys.dart';

class DeleteAppUsageCommand implements IRequest<DeleteAppUsageCommandResponse> {
  final String id;

  DeleteAppUsageCommand({required this.id});
}

class DeleteAppUsageCommandResponse {
  final String id;
  final DateTime deletedDate;

  DeleteAppUsageCommandResponse({required this.id, required this.deletedDate});
}

class DeleteAppUsageCommandHandler implements IRequestHandler<DeleteAppUsageCommand, DeleteAppUsageCommandResponse> {
  final IAppUsageRepository _appUsageRepository;
  final IAppUsageTagRepository _appUsageTagRepository;
  final IAppUsageTimeRecordRepository _appUsageTimeRecordRepository;
  final IAppUsageEvents? _appUsageEvents;
  final ISyncCascadeService _syncCascadeService;

  DeleteAppUsageCommandHandler({
    required IAppUsageRepository appUsageRepository,
    required IAppUsageTagRepository appUsageTagRepository,
    required IAppUsageTimeRecordRepository appUsageTimeRecordRepository,
    IAppUsageEvents? appUsageEvents,
    required ISyncCascadeService syncCascadeService,
  })  : _appUsageRepository = appUsageRepository,
        _appUsageTagRepository = appUsageTagRepository,
        _appUsageTimeRecordRepository = appUsageTimeRecordRepository,
        _appUsageEvents = appUsageEvents,
        _syncCascadeService = syncCascadeService;

  @override
  Future<DeleteAppUsageCommandResponse> call(DeleteAppUsageCommand request) async {
    AppUsage? appUsage = await _appUsageRepository.getById(request.id);
    if (appUsage == null) {
      throw BusinessException('App usage not found', AppUsageTranslationKeys.appUsageNotFoundError);
    }

    // Cascade delete: Delete all related entities first, stamped with the
    // root app usage as their tombstone cause (D5b).
    await _syncCascadeService.withCause('app_usage_table', appUsage.id, () async {
      await _deleteRelatedEntities(request.id);
      await _appUsageRepository.delete(appUsage);
    });
    _appUsageEvents?.notifyAppUsageDeleted(appUsage.id);

    return DeleteAppUsageCommandResponse(
      id: appUsage.id,
      deletedDate: appUsage.deletedDate!,
    );
  }

  /// Deletes all entities related to the app usage
  Future<void> _deleteRelatedEntities(String appUsageId) async {
    // Delete app usage tags. The tag list leaves out links to deleted tags, and those must go too.
    final appUsageTags = await _appUsageTagRepository.getAll(
      customWhereFilter: CustomWhereFilter('app_usage_id = ?', [appUsageId]),
    );
    for (final appUsageTag in appUsageTags) {
      await _appUsageTagRepository.delete(appUsageTag);
    }

    // Delete app usage time records
    final appUsageTimeRecords = await _appUsageTimeRecordRepository.getByAppUsageId(appUsageId);
    for (final appUsageTimeRecord in appUsageTimeRecords) {
      await _appUsageTimeRecordRepository.delete(appUsageTimeRecord);
    }
  }
}
