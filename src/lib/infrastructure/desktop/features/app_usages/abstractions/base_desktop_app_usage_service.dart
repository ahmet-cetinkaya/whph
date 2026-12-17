import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:whph/core/application/features/app_usages/services/abstraction/base_app_usage_service.dart';
import 'package:whph/core/application/shared/services/abstraction/i_application_transaction_service.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';

abstract class BaseDesktopAppUsageService extends BaseAppUsageService {
  String _activeDesktopWindowOutput = '';
  int _activeDesktopWindowTime = 0;
  int _consecutiveFailures = 0;
  Timer? _intervalTimer;

  BaseDesktopAppUsageService(
    super.appUsageRepository,
    super.appUsageTimeRecordRepository,
    super.appUsageTagRuleRepository,
    super.appUsageTagRepository,
    super.appUsageFilterService,
    super.deviceIds,
  );

  @protected
  Future<String?> getActiveWindow();

  @override
  Future<void> startTracking({ApplicationMutationGuard? authorizeCommit}) async {
    await ensureMutationAuthorized(authorizeCommit);
    _intervalTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      String? currentWindow = await getActiveWindow(); // <windowTitle>,<windowProcess>,<duration>

      if (currentWindow == null || currentWindow.trim().isEmpty || currentWindow == ',') {
        _consecutiveFailures++;
        if (_consecutiveFailures > 10 && isTrackingActiveWindowWorking.value) {
          isTrackingActiveWindowWorking.value = false;
        }
        return;
      }

      _consecutiveFailures = 0;
      if (!isTrackingActiveWindowWorking.value) {
        isTrackingActiveWindowWorking.value = true;
      }

      if (currentWindow != _activeDesktopWindowOutput) {
        if (_activeDesktopWindowOutput.isNotEmpty) {
          final appName = resolveAppName(_activeDesktopWindowOutput);
          await saveTimeRecord(appName, _activeDesktopWindowTime);
          Logger.debug('Saving time record for $appName: $_activeDesktopWindowTime seconds');
        }

        _activeDesktopWindowOutput = currentWindow;
        _activeDesktopWindowTime = 0;
      }

      _activeDesktopWindowTime += 1;
    });
  }

  /// Resolves the app name from the native `<windowTitle>,<windowProcess>` output.
  ///
  /// Window titles can contain commas (browser tab titles do), process and class names do not,
  /// so the output is split on its last comma to keep every tab of an app under one app name.
  @visibleForTesting
  static String resolveAppName(String activeWindowOutput) {
    final separatorIndex = activeWindowOutput.lastIndexOf(',');
    if (separatorIndex < 0) return _extractAppNameFromTitle(activeWindowOutput);

    final windowTitle = activeWindowOutput.substring(0, separatorIndex);
    final windowProcess = activeWindowOutput.substring(separatorIndex + 1);
    const unknownProcessName = 'unknown';
    return windowProcess.isNotEmpty && windowProcess != unknownProcessName
        ? windowProcess
        : _extractAppNameFromTitle(windowTitle);
  }

  static String _extractAppNameFromTitle(String windowTitle) {
    final commonSeparators = [' - ', ' | ', ' :: ', ' • ', ' › ', ' » ', ' — ', ' – '];
    for (var separator in commonSeparators) {
      if (windowTitle.contains(separator)) {
        var parts = windowTitle.split(separator);
        var lastPart = parts.last.trim();
        return lastPart;
      }
    }

    return windowTitle;
  }

  @override
  Future<void> stopTracking() async {
    _intervalTimer?.cancel();
    super.stopTracking();
  }
}
