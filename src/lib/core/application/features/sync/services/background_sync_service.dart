import 'package:whph/core/application/features/sync/services/abstraction/i_background_execution.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_peer_connector.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';

const String _component = 'BackgroundSyncService';

/// The two reasons to keep working in the background: server mode, and a sync
/// the user started. Background execution is held while either of them lasts.
class BackgroundSyncService {
  final IBackgroundExecution _execution;
  final ISyncServerControl _server;
  final Future<bool> Function() _hadSyncedServerMode;
  bool _isServing = false;
  int _userSyncCount = 0;
  // A Stop from outside the app holds until the user asks for something again.
  bool _isStoppedByUser = false;

  BackgroundSyncService({
    required IBackgroundExecution execution,
    required ISyncServerControl server,
    required Future<bool> Function() hadSyncedServerMode,
  })  : _execution = execution,
        _server = server,
        _hadSyncedServerMode = hadSyncedServerMode {
    _execution.setStopRequestHandler(_onStopRequested);
    _server.runningChanges.listen(_onServerRunningChanged);
  }

  /// Starts server mode when this device had it on.
  Future<void> restoreServerMode() async {
    if (await _execution.readServerMode() != true) return;

    await _serve();
  }

  /// `true` once, on a device that had server mode on while it was still a
  /// synced setting: the choice is per device now, and starts off.
  Future<bool> takePerDeviceNotice() async {
    if (await _execution.readServerMode() != null) return false;
    if (!await _hadSyncedServerMode()) return false;

    await _execution.saveServerMode(false);
    return true;
  }

  /// Returns `false` when the server cannot start.
  Future<bool> turnServerModeOn() async {
    if (!await _serve()) return false;

    await _execution.saveServerMode(true);
    return true;
  }

  Future<void> turnServerModeOff() async {
    await _stopServing();
    await _releaseWhenIdle();
  }

  /// Runs [sync], holding background execution until it ends.
  Future<T> whileSyncing<T>(Future<T> Function() sync) async {
    _userSyncCount++;
    _isStoppedByUser = false;
    try {
      await _start();
      return await sync();
    } finally {
      _userSyncCount--;
      await _releaseWhenIdle();
    }
  }

  /// A start the system refused is tried again each time the app is in front.
  Future<void> onAppVisible() async {
    if (_isNeeded) await _start();
  }

  bool get _isNeeded => !_isStoppedByUser && (_isServing || _userSyncCount > 0);

  Future<bool> _serve() async {
    if (!await _server.start()) return false;

    _isServing = true;
    _isStoppedByUser = false;
    await _start();
    return true;
  }

  // Nothing is released here: the platform ends the execution itself.
  Future<void> _onStopRequested() async {
    _isStoppedByUser = true;
    await _stopServing();
  }

  Future<void> _stopServing() async {
    await _execution.saveServerMode(false);
    _isServing = false;
    await _server.stop();
  }

  /// The server was stopped by someone else (for example the MCP tool).
  Future<void> _onServerRunningChanged(bool isRunning) async {
    if (isRunning || !_isServing) return;

    _isServing = false;
    await _releaseWhenIdle();
  }

  // Never starts: this also runs when the app is no longer in front.
  Future<void> _releaseWhenIdle() async {
    if (!_isNeeded) await _execution.stop();
  }

  Future<void> _start() async {
    if (!await _execution.start()) {
      Logger.warning('Background execution was refused', component: _component);
    }
  }
}
