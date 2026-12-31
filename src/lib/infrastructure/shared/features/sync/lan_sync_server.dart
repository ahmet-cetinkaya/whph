import 'dart:async';
import 'dart:io';

import 'package:whph/core/application/features/sync/models/sync_pairing_models.dart';
import 'package:whph/core/domain/shared/utils/logger.dart';
import 'package:whph/core/domain/shared/utils/network_utils.dart';
import 'package:whph/infrastructure/shared/features/sync/lan_connection_limits.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_peer_connector.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_session_host.dart';
import 'package:whph/infrastructure/shared/features/sync/legacy_sync_responder.dart';
import 'package:whph/infrastructure/shared/features/sync/pairing_rate_limiter.dart';
import 'package:whph/infrastructure/shared/features/sync/web_socket_sync_transport.dart';

/// TCP port of the LAN sync server.
const int lanSyncPort = syncLanPort;

/// WebSocket sub-protocol of an authenticated sync session (Noise `XX`).
const String lanSyncSubprotocol = 'whph-sync.1';

/// WebSocket sub-protocol of a QR pairing handshake (Noise `XXpsk3`).
const String lanPairingSubprotocol = 'whph-pair.1';

/// Time after which a connection without a sub-protocol is closed, however
/// much it keeps sending.
const Duration legacyConnectionLifetime = Duration(seconds: 30);

/// Total time a sync or pairing connection has to finish its handshake.
const Duration lanHandshakeDeadline = Duration(seconds: 10);

/// Frames a responder reads until the peer is authenticated: Noise messages 1
/// and 3, and for pairing the mode byte before them.
const int _syncHandshakeFrames = 2;
const int _pairingHandshakeFrames = 3;

const String _component = 'LanSyncServer';

/// Consolidated LAN server (D7, D10): one WebSocket listener for sync
/// sessions, pairing handshakes and the legacy v0.24.3 responder.
///
/// Start and stop are the desktop server toggle (PB-6): a stopped server does
/// not listen, so a connection attempt is refused by the OS.
class LanSyncServer implements ISyncServerControl {
  final ISyncSessionHost _host;
  final LegacySyncResponder _legacyResponder;
  final PairingRateLimiter _pairingLimiter;
  final LanConnectionLimits _limits;
  final int _requestedPort;
  final InternetAddress _bindAddress;
  final bool Function(String address) _isAllowedSource;
  final Duration _handshakeDeadline;
  final Duration _idleFrameTimeout;
  final Duration _legacyLifetime;
  final Set<WebSocket> _sockets = {};
  final StreamController<bool> _runningChanges = StreamController<bool>.broadcast();
  HttpServer? _server;

  LanSyncServer({
    required ISyncSessionHost host,
    LegacyDeviceRegistry? legacyRegistry,
    PairingRateLimiter? pairingLimiter,
    LanConnectionLimits? limits,
    int port = lanSyncPort,
    InternetAddress? bindAddress,
    bool Function(String address)? isAllowedSource,
    Duration handshakeDeadline = lanHandshakeDeadline,
    Duration idleFrameTimeout = defaultIdleFrameTimeout,
    Duration legacyLifetime = legacyConnectionLifetime,
  })  : _host = host,
        _legacyResponder = LegacySyncResponder(
          presence: host.presence,
          registry: legacyRegistry ?? LegacyDeviceRegistry(),
        ),
        _pairingLimiter = pairingLimiter ?? PairingRateLimiter(),
        _limits = limits ?? LanConnectionLimits(),
        _requestedPort = port,
        _bindAddress = bindAddress ?? InternetAddress.anyIPv4,
        _isAllowedSource = isAllowedSource ?? NetworkUtils.isPrivateIP,
        _handshakeDeadline = handshakeDeadline,
        _idleFrameTimeout = idleFrameTimeout,
        _legacyLifetime = legacyLifetime;

  @override
  bool get isRunning => _server != null;

  @override
  Stream<bool> get runningChanges => _runningChanges.stream;

  /// The bound port; `null` while stopped.
  int? get port => _server?.port;

  int get activeConnectionCount => _limits.activeCount;

  /// Starts listening. Returns `false` when the port cannot be bound.
  @override
  Future<bool> start() async {
    if (_server != null) return true;
    try {
      final server = await HttpServer.bind(_bindAddress, _requestedPort);
      _server = server;
      _runningChanges.add(true);
      unawaited(_serve(server));
      Logger.info('LAN sync server listening on port ${server.port}', component: _component);
      return true;
    } on SocketException catch (error) {
      Logger.warning('LAN sync server could not start: ${error.message}', component: _component);
      return false;
    }
  }

  /// Stops listening and closes every open connection.
  @override
  Future<void> stop() async {
    final server = _server;
    _server = null;
    if (server != null) _runningChanges.add(false);
    await server?.close(force: true);
    for (final socket in _sockets.toList()) {
      await socket.close(WebSocketStatus.goingAway);
    }
    _sockets.clear();
  }

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handleRequest(request));
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final source = request.connectionInfo?.remoteAddress.address ?? '';
    if (!_isAllowedSource(source)) return _refuse(request, HttpStatus.forbidden);
    if (!WebSocketTransformer.isUpgradeRequest(request)) return _refuse(request, HttpStatus.upgradeRequired);
    final protocol = _requestedProtocol(request);
    if (protocol == lanPairingSubprotocol && !_pairingAdmitted(source)) {
      return _refuse(request, HttpStatus.tooManyRequests);
    }
    final isLegacy = protocol == null;
    final pending = isLegacy ? null : _limits.tryAdmitPending(source);
    final isAdmitted = isLegacy ? _limits.tryAdmitLegacy(source) : pending != null;
    if (!isAdmitted) return _refuse(request, HttpStatus.serviceUnavailable);
    try {
      final socket = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: protocol == null ? null : (_) => protocol,
        // Noise frames do not compress, and a compressed capture would hide
        // the plaintext of the SC-004 control.
        compression: CompressionOptions.compressionOff,
      );
      _sockets.add(socket);
      try {
        if (pending == null) {
          await _serveLegacy(socket, source);
        } else {
          await _serveSession(socket, protocol!, pending);
        }
      } finally {
        _sockets.remove(socket);
      }
    } on Object catch (error) {
      Logger.debug('LAN connection ended: ${error.runtimeType}', component: _component);
    } finally {
      pending == null ? _limits.releaseLegacy(source) : _limits.releasePending(pending);
    }
  }

  bool _pairingAdmitted(String source) => _pairingLimiter.tryAcquire(source);

  String? _requestedProtocol(HttpRequest request) {
    final offered = request.headers['sec-websocket-protocol']?.expand((v) => v.split(',')).map((v) => v.trim()) ?? [];
    for (final protocol in [lanSyncSubprotocol, lanPairingSubprotocol]) {
      if (offered.contains(protocol)) return protocol;
    }
    return null;
  }

  Future<void> _refuse(HttpRequest request, int status) async {
    request.response.statusCode = status;
    await request.response.close();
  }

  Future<void> _serveSession(
    WebSocket socket,
    String protocol,
    LanPendingConnection pending,
  ) async {
    final isPairing = protocol == lanPairingSubprotocol;
    late final Timer deadline;
    final transport = WebSocketSyncTransport(
      socket,
      idleFrameTimeout: _idleFrameTimeout,
      handshakeFrames: isPairing ? _pairingHandshakeFrames : _syncHandshakeFrames,
      onHandshakeRead: () {
        deadline.cancel();
        _limits.keep(pending);
      },
    );
    deadline = Timer(_handshakeDeadline, () => unawaited(transport.close()));
    pending.closeWith(() => unawaited(transport.close()));
    try {
      if (isPairing) {
        await _host.pair(transport, pending.source);
      } else {
        final result = await _host.respond(transport, pending.source);
        Logger.debug('LAN session ended: ${result.runtimeType}', component: _component);
      }
    } finally {
      deadline.cancel();
      await transport.close();
    }
  }

  Future<void> _serveLegacy(WebSocket socket, String source) async {
    var pending = Future<void>.value();
    final done = Completer<void>();
    final lifetime = Timer(_legacyLifetime, () => socket.close(WebSocketStatus.normalClosure));
    socket.listen(
      (message) {
        pending = pending.then((_) => _answerLegacy(socket, message, source));
      },
      onDone: () => unawaited(pending.whenComplete(_completeOnce(done))),
      onError: (_) => _completeOnce(done)(),
      cancelOnError: true,
    );
    try {
      await done.future;
    } finally {
      lifetime.cancel();
    }
  }

  void Function() _completeOnce(Completer<void> completer) => () => completer.isCompleted ? null : completer.complete();

  Future<void> _answerLegacy(WebSocket socket, Object? message, String source) async {
    if (message is! String) return socket.close(WebSocketStatus.unsupportedData);
    final reply = await _legacyResponder.handle(message, source: source);
    if (reply == null || socket.readyState != WebSocket.open) return;
    try {
      socket.add(reply);
    } on StateError {
      // `readyState` stays open for a while after this side closes the socket.
      Logger.debug('LAN reply dropped: the connection is closing', component: _component);
    }
  }
}
