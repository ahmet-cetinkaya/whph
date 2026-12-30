import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:whph/core/application/features/sync/services/background_sync_service.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_peer_connector.dart';
import 'package:whph/presentation/ui/features/sync/constants/sync_translation_keys.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_notification_service.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';
import 'package:whph/presentation/ui/shared/utils/overlay_notification_helper.dart';

/// Mixin for handling Android server mode functionality in sync devices page.
mixin ServerModeMixin<T extends StatefulWidget> on State<T> {
  // Services to be provided by the implementing class
  ITranslationService get translationService;
  BackgroundSyncService get backgroundSync;
  INotificationService get notificationService;
  ISyncServerControl? get syncServer;

  StreamSubscription<bool>? _serverChanges;
  bool _isServerMode = false;
  bool get isServerMode => _isServerMode;
  set isServerMode(bool value) => _isServerMode = value;

  /// Restores this device's server mode and follows the server from then on,
  /// so that a Stop from the notification shows here too.
  Future<void> loadServerModePreference() async {
    final server = syncServer;
    if (!Platform.isAndroid || server == null) return;

    try {
      _serverChanges = server.runningChanges.listen(_showServerMode);
      _showServerMode(server.isRunning);
      if (!server.isRunning) await backgroundSync.restoreServerMode();
      if (await backgroundSync.takePerDeviceNotice()) _showMessage(SyncTranslationKeys.serverModePerDevice);
    } catch (e) {
      Logger.error('Failed to load server mode preference: ${e.runtimeType}');
    }
  }

  void stopFollowingServerMode() => _serverChanges?.cancel();

  void _showServerMode(bool isRunning) {
    if (mounted) setState(() => _isServerMode = isRunning);
  }

  void _showMessage(String translationKey) {
    if (!mounted) return;
    OverlayNotificationHelper.showInfo(
      context: context,
      message: translationService.translate(translationKey),
      duration: const Duration(seconds: 6),
    );
  }

  /// Toggle server mode on/off
  Future<void> toggleServerMode() async {
    if (!Platform.isAndroid || syncServer == null) return;

    try {
      if (_isServerMode) {
        // Stop server mode
        Logger.info('Stopping mobile sync server mode...');
        await backgroundSync.turnServerModeOff();

        setState(() {
          _isServerMode = false;
        });

        if (mounted) {
          OverlayNotificationHelper.showInfo(
            context: context,
            message: translationService.translate(SyncTranslationKeys.serverModeStopped),
            duration: const Duration(seconds: 3),
          );
        }
      } else {
        // Start server mode
        Logger.info('Starting mobile sync server mode...');

        if (mounted) {
          OverlayNotificationHelper.showLoading(
            context: context,
            message: translationService.translate(SyncTranslationKeys.serverModeStarting),
            duration: const Duration(seconds: 10),
          );
        }

        final success = await backgroundSync.turnServerModeOn();
        if (success) await _askForNotificationPermission();

        if (mounted) {
          OverlayNotificationHelper.hideNotification();

          if (success) {
            setState(() {
              _isServerMode = true;
            });

            if (mounted) {
              OverlayNotificationHelper.showSuccess(
                context: context,
                message: translationService.translate(SyncTranslationKeys.serverModeActive),
                duration: const Duration(seconds: 4),
              );
            }
          } else {
            OverlayNotificationHelper.showError(
              context: context,
              message: translationService.translate(SyncTranslationKeys.serverModeStartFailed),
              duration: const Duration(seconds: 4),
            );
          }
        }
      }
    } catch (e) {
      Logger.error('Error toggling server mode: ${e.runtimeType}');
      if (mounted) {
        OverlayNotificationHelper.hideNotification();
        OverlayNotificationHelper.showError(
          context: context,
          message: '${translationService.translate(SyncTranslationKeys.serverModeError)}: ${e.toString()}',
          duration: const Duration(seconds: 3),
        );
      }
    }
  }

  // Without it the service still runs, but its notification and Stop are hidden.
  Future<void> _askForNotificationPermission() async {
    if (await notificationService.checkPermissionStatus()) return;

    await notificationService.requestPermission();
  }
}
