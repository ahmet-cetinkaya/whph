import 'dart:async';
import 'dart:io';
import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:whph/core/application/features/sync/services/background_sync_service.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/infrastructure/android/constants/android_app_constants.dart';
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
  AppLifecycleListener? _resumeListener;
  bool _isServerMode = false;
  bool get isServerMode => _isServerMode;
  set isServerMode(bool value) => _isServerMode = value;
  bool _areNotificationsOff = false;
  bool get areNotificationsOff => _areNotificationsOff;

  /// Restores this device's server mode and follows the server from then on,
  /// so that a Stop from the notification shows here too.
  Future<void> loadServerModePreference() async {
    final server = syncServer;
    if (!Platform.isAndroid || server == null) return;

    try {
      _serverChanges = server.runningChanges.listen(_showServerMode);
      // The permission can change in the system's settings while this page stays open.
      _resumeListener = AppLifecycleListener(onResume: _checkNotificationPermission);
      _showServerMode(server.isRunning);
      if (!server.isRunning) await backgroundSync.restoreServerMode();
      if (await backgroundSync.takePerDeviceNotice()) _showMessage(SyncTranslationKeys.serverModePerDevice);
      await _checkNotificationPermission();
    } catch (e) {
      Logger.error('Failed to load server mode preference: ${e.runtimeType}');
    }
  }

  void stopFollowingServerMode() {
    _serverChanges?.cancel();
    _resumeListener?.dispose();
  }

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
    if (!await notificationService.checkPermissionStatus()) await notificationService.requestPermission();
    await _checkNotificationPermission();
  }

  Future<void> _checkNotificationPermission() async {
    final areOff = !await notificationService.checkPermissionStatus();
    if (mounted) setState(() => _areNotificationsOff = areOff);
  }

  /// Opens the system's list of battery exemptions, or the app's own settings where there is no list.
  Future<void> openBatterySettings() async {
    try {
      await const AndroidIntent(action: 'android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS').launch();
    } catch (e) {
      Logger.warning('Battery exemption list could not be opened: ${e.runtimeType}');
      await const AndroidIntent(
        action: 'android.settings.APPLICATION_DETAILS_SETTINGS',
        data: 'package:${AndroidAppConstants.packageName}',
      ).launch();
    }
  }
}
