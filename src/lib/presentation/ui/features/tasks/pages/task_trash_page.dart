import 'package:flutter/material.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/commands/restore_task_trash_entry_command.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_trash_query.dart';
import 'package:whph/core/application/features/tasks/services/task_trash_grouping.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/main.dart';
import 'package:whph/presentation/ui/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/presentation/ui/shared/constants/app_theme.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';
import 'package:whph/presentation/ui/shared/utils/overlay_notification_helper.dart';

/// The deleted tasks, newest deletion first, each of which can be restored.
class TaskTrashPage extends StatefulWidget {
  const TaskTrashPage({super.key});

  @override
  State<TaskTrashPage> createState() => _TaskTrashPageState();
}

class _TaskTrashPageState extends State<TaskTrashPage> {
  final Mediator _mediator = container.resolve<Mediator>();
  final ITranslationService _translationService = container.resolve<ITranslationService>();
  late Future<List<TaskTrashEntry>> _entries = _load();
  bool _isRestoring = false;

  Future<List<TaskTrashEntry>> _load() async {
    final response = await _mediator.send<GetTaskTrashQuery, GetTaskTrashQueryResponse>(GetTaskTrashQuery());
    return response.entries;
  }

  void _reload() => setState(() {
        _entries = _load();
      });

  Future<void> _restore(TaskTrashEntry entry) async {
    setState(() => _isRestoring = true);
    try {
      final response = await _mediator.send<RestoreTaskTrashEntryCommand, RestoreTaskTrashEntryCommandResponse>(
          RestoreTaskTrashEntryCommand(taskId: entry.task.id));
      if (mounted && response.wasOldDeletion) {
        OverlayNotificationHelper.showInfo(
          context: context,
          message: _translationService.translate(TaskTranslationKeys.trashOldDeletionNotice),
          duration: const Duration(seconds: 8),
        );
      }
    } catch (error, stackTrace) {
      Logger.error('Could not restore a deleted task', error: error, stackTrace: stackTrace);
      if (mounted) {
        OverlayNotificationHelper.showError(
          context: context,
          message: _translationService.translate(TaskTranslationKeys.trashRestoreError),
        );
      }
    }
    if (!mounted) return;
    setState(() => _isRestoring = false);
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_translationService.translate(TaskTranslationKeys.trashTitle))),
      body: FutureBuilder<List<TaskTrashEntry>>(
        future: _entries,
        builder: (context, snapshot) {
          // While reading again after a restore, the list stays, and with it the scroll position.
          if (snapshot.connectionState != ConnectionState.done && !snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) return _buildLoadError();
          final entries = snapshot.requireData;
          if (entries.isEmpty) {
            return Center(child: Text(_translationService.translate(TaskTranslationKeys.trashEmpty)));
          }
          return ListView.builder(
            padding: const EdgeInsets.all(AppTheme.sizeMedium),
            itemCount: entries.length,
            itemBuilder: (context, index) => _buildEntry(context, entries[index]),
          );
        },
      ),
    );
  }

  Widget _buildLoadError() => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_translationService.translate(TaskTranslationKeys.trashLoadError)),
            const SizedBox(height: AppTheme.sizeMedium),
            ElevatedButton(
              onPressed: _reload,
              child: Text(_translationService.translate(TaskTranslationKeys.trashRetry)),
            ),
          ],
        ),
      );

  Widget _buildEntry(BuildContext context, TaskTrashEntry entry) {
    final localizations = MaterialLocalizations.of(context);
    final deletedAt = entry.task.deletedAt.toLocal();
    final subtaskCount = entry.members.length - 1;
    final details = [
      '${localizations.formatMediumDate(deletedAt)} ${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(deletedAt))}',
      if (subtaskCount > 0)
        _translationService.translate(TaskTranslationKeys.trashSubtaskCount, namedArgs: {'count': '$subtaskCount'}),
    ];
    return Card(
      key: ValueKey(entry.task.id),
      child: ListTile(
        title: Text(entry.task.title),
        subtitle: Text(details.join(' · ')),
        trailing: TextButton(
          onPressed: _isRestoring ? null : () => _restore(entry),
          child: Text(_translationService.translate(TaskTranslationKeys.trashRestore)),
        ),
      ),
    );
  }
}
