import 'dart:async';
import 'dart:io';

import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_relay_client.dart';
import 'package:whph/core/application/features/sync/services/sync_progress_tracker.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/infrastructure/shared/features/sync/web_socket_sync_transport.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

/// Time allowed to open the WebSocket to the relay.
const Duration relayConnectTimeout = Duration(seconds: 15);

/// Longest a relay session may run. The engine runs sessions one after the
/// other, so a stalled relay must not hold back the LAN peers behind it.
const Duration relaySessionDeadline = Duration(minutes: 15);

const String _relaySyncPath = '/sync';
const String _component = 'RelaySyncClient';

/// Client of the self-hosted relay: opens the WebSocket and runs the initiator
/// side of the session in relay mode over [device].
class RelaySyncClient implements ISyncRelayClient {
  final AsyncSessionDevice _device;
  final SessionHooks _hooks;
  final SyncProgressTracker? _progress;
  final Duration _connectTimeout;
  final Duration _sessionDeadline;
  final Duration _firstFrameTimeout;
  final Duration _idleFrameTimeout;

  const RelaySyncClient({
    required AsyncSessionDevice device,
    SessionHooks hooks = const SessionHooks(),
    SyncProgressTracker? progress,
    Duration connectTimeout = relayConnectTimeout,
    Duration sessionDeadline = relaySessionDeadline,
    Duration firstFrameTimeout = defaultFirstFrameTimeout,
    Duration idleFrameTimeout = defaultIdleFrameTimeout,
  })  : _device = device,
        _hooks = hooks,
        _progress = progress,
        _connectTimeout = connectTimeout,
        _sessionDeadline = sessionDeadline,
        _firstFrameTimeout = firstFrameTimeout,
        _idleFrameTimeout = idleFrameTimeout;

  @override
  Future<SessionResult> sync(SyncRelayConfig relay) async {
    final ISyncTransport transport;
    try {
      transport = await _connect(relay);
    } on Object catch (error) {
      // A refusal such as HTTP 429 pacing is not a failure of the relay: the next run tries again.
      Logger.debug('relay connect failed: ${error.runtimeType}', component: _component);
      return SessionFailed(SessionStats(), relay.peerId, SessionFailure.notReachable);
    }
    final deadline = Timer(_sessionDeadline, () => unawaited(transport.close()));
    try {
      return await AsyncSyncSession(
        _device,
        transport,
        initiator: true,
        expectedPeer: relay.peerId,
        hooks: _hooks,
        relay: relay.toEndpoint(),
        onProgress: (processed, total) => _progress?.report(relay.peerId, processed, total),
      ).run();
    } finally {
      deadline.cancel();
      await transport.close();
    }
  }

  Future<ISyncTransport> _connect(SyncRelayConfig relay) async {
    final socket = await WebSocket.connect(
      _relayUri(relay.url).toString(),
      compression: CompressionOptions.compressionOff,
    ).timeout(_connectTimeout);
    return WebSocketSyncTransport(socket, firstFrameTimeout: _firstFrameTimeout, idleFrameTimeout: _idleFrameTimeout);
  }
}

/// The relay's sync endpoint for a configured [url]: a `ws` or `wss` address,
/// with the sync path when the address names none.
Uri _relayUri(String url) {
  final uri = Uri.parse(url);
  if (uri.scheme != 'ws' && uri.scheme != 'wss') throw FormatException('a relay address is ws or wss: ${uri.scheme}');
  return uri.path.isEmpty || uri.path == '/' ? uri.replace(path: _relaySyncPath) : uri;
}
