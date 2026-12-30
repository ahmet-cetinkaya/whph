import 'package:flutter/services.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_background_execution.dart';
import 'package:whph/infrastructure/android/constants/android_app_constants.dart';

/// Drives `SyncForegroundService` and its preferences file.
class AndroidBackgroundExecution implements IBackgroundExecution {
  final MethodChannel _channel = MethodChannel(AndroidAppConstants.channels.backgroundSync);

  @override
  Future<bool> start() async => await _channel.invokeMethod<bool>('start') ?? false;

  @override
  Future<void> stop() => _channel.invokeMethod<void>('stop');

  @override
  Future<bool?> readServerMode() => _channel.invokeMethod<bool>('readServerMode');

  @override
  Future<void> saveServerMode(bool isEnabled) => _channel.invokeMethod<void>('saveServerMode', isEnabled);

  @override
  void setStopRequestHandler(Future<void> Function() handler) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopRequested') await handler();
    });
  }
}
