import 'dart:async';

import 'package:whph/core/application/features/tasks/commands/undo_task_deletion_command.dart';
import 'package:whph/core/application/features/tasks/models/task_deletion.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/presentation/ui/features/tasks/components/task_undo_offers.dart';
import 'package:whph/presentation/ui/shared/utils/overlay_notification_helper.dart';
import 'package:flutter/material.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/commands/delete_task_command.dart';
import 'package:whph/main.dart';
import 'package:whph/presentation/ui/shared/constants/shared_translation_keys.dart';
import 'package:whph/presentation/ui/shared/constants/shared_ui_constants.dart';
import 'package:acore/utils/dialog_size.dart';
import 'package:whph/presentation/ui/shared/utils/async_error_handler.dart';
import 'package:whph/presentation/ui/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';
import 'package:acore/utils/responsive_dialog_helper.dart';

class TaskDeleteButton extends StatefulWidget {
  final String taskId;
  final VoidCallback? onDeleteSuccess;
  final Color? buttonColor;
  final Color? buttonBackgroundColor;

  const TaskDeleteButton({
    super.key,
    required this.taskId,
    this.onDeleteSuccess,
    this.buttonColor,
    this.buttonBackgroundColor,
  });

  @override
  State<TaskDeleteButton> createState() => _TaskDeleteButtonState();
}

class _TaskDeleteButtonState extends State<TaskDeleteButton> {
  final Mediator _mediator = container.resolve<Mediator>();
  final ITranslationService _translationService = container.resolve<ITranslationService>();

  Future<void> _deleteTask(BuildContext context) async {
    // Taken before the delete: the page that holds this button closes after it.
    final overlay = Overlay.of(context, rootOverlay: true);
    await AsyncErrorHandler.executeVoid(
      context: context,
      errorMessage: _translationService.translate(TaskTranslationKeys.taskDeleteError),
      operation: () async {
        final command = DeleteTaskCommand(id: widget.taskId);
        final response = await _mediator.send<DeleteTaskCommand, DeleteTaskCommandResponse>(command);
        _offerUndo(overlay, response.deletion);
      },
      onSuccess: () {
        // Notify task deleted with task ID as non-nullable parameter

        if (widget.onDeleteSuccess != null) {
          widget.onDeleteSuccess!();
        }
      },
    );
  }

  void _offerUndo(OverlayState overlay, TaskDeletion deletion) {
    TaskUndoOffers.show(
      overlay,
      message:
          _translationService.translate(TaskTranslationKeys.taskDeletedMessage, namedArgs: {'title': deletion.title}),
      undoLabel: _translationService.translate(TaskTranslationKeys.taskDeleteUndo),
      onUndo: () => unawaited(_undo(overlay, deletion)),
    );
  }

  Future<void> _undo(OverlayState overlay, TaskDeletion deletion) async {
    try {
      await _mediator
          .send<UndoTaskDeletionCommand, UndoTaskDeletionCommandResponse>(UndoTaskDeletionCommand(deletion: deletion));
    } catch (error, stackTrace) {
      Logger.error('Could not undo a task deletion', error: error, stackTrace: stackTrace);
      if (!overlay.mounted) return;
      OverlayNotificationHelper.showError(
        context: overlay.context,
        message: _translationService.translate(TaskTranslationKeys.taskDeleteUndoError),
      );
    }
  }

  Future<void> _confirmDelete(BuildContext context) async {
    bool? confirmed = await ResponsiveDialogHelper.showResponsiveDialog<bool>(
      context: context,
      size: DialogSize.min,
      child: AlertDialog(
        title: Text(_translationService.translate(TaskTranslationKeys.taskDeleteTitle)),
        content: Text(_translationService.translate(TaskTranslationKeys.taskDeleteMessage)),
        actions: [
          TextButton(
            onPressed: () => _cancelDelete(context),
            child: Text(_translationService.translate(SharedTranslationKeys.cancelButton)),
          ),
          TextButton(
            onPressed: () => _confirmDeleteAction(context),
            child: Text(_translationService.translate(SharedTranslationKeys.deleteButton)),
          ),
        ],
      ),
    );

    if (confirmed == true && context.mounted) _deleteTask(context);
  }

  void _cancelDelete(BuildContext context) {
    Navigator.of(context).pop(false);
  }

  void _confirmDeleteAction(BuildContext context) {
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: () => _confirmDelete(context),
      icon: Icon(SharedUiConstants.deleteIcon),
      color: widget.buttonColor,
      style: ButtonStyle(
        backgroundColor:
            widget.buttonBackgroundColor != null ? WidgetStatePropertyAll<Color>(widget.buttonBackgroundColor!) : null,
      ),
      tooltip: _translationService.translate(SharedTranslationKeys.deleteButton),
    );
  }
}
