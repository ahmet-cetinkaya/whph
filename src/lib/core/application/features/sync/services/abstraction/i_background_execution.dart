/// What the platform does for sync while the app is not in front (Android: a
/// foreground service), and where this device keeps its server mode choice.
abstract interface class IBackgroundExecution {
  /// Returns `false` when the system refuses.
  Future<bool> start();

  Future<void> stop();

  /// `null` while the user has made no choice on this device.
  Future<bool?> readServerMode();

  Future<void> saveServerMode(bool isEnabled);

  /// [handler] runs when the user stops background sync from outside the app.
  /// The platform ends the execution itself once it returns.
  void setStopRequestHandler(Future<void> Function() handler);
}

/// Platforms that do not suspend the app have nothing to hold and no
/// per-device server mode.
class NoBackgroundExecution implements IBackgroundExecution {
  const NoBackgroundExecution();

  @override
  Future<bool> start() async => true;

  @override
  Future<void> stop() async {}

  @override
  Future<bool?> readServerMode() async => null;

  @override
  Future<void> saveServerMode(bool isEnabled) async {}

  @override
  void setStopRequestHandler(Future<void> Function() handler) {}
}
