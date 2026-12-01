import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';

/// Default relay frame timeouts (FR-103 hardening): a connection that never
/// finishes its handshake, or a session that goes silent, is closed so one
/// client cannot hold a mailbox or the shared session slot forever.
const defaultFirstFrameTimeout = Duration(seconds: 10);
const defaultIdleFrameTimeout = Duration(seconds: 90);

/// [ISyncTransport] over one relay [WebSocket], with first-frame and idle
/// timeouts. Mirrors the app-side LAN transport's semantics so the relay and
/// the clients agree on when a connection is dead.
final class RelayWebSocketTransport implements ISyncTransport {
  RelayWebSocketTransport(
    this._socket, {
    this.firstFrameTimeout = defaultFirstFrameTimeout,
    this.idleFrameTimeout = defaultIdleFrameTimeout,
  }) {
    _subscription = _socket.listen(_onMessage, onDone: _onRemoteDone, onError: (_) => _onRemoteDone());
  }

  final WebSocket _socket;
  final Duration firstFrameTimeout;
  final Duration idleFrameTimeout;

  final Queue<Uint8List> _inbox = Queue();
  final Queue<Completer<Uint8List>> _waiting = Queue();
  late final StreamSubscription<dynamic> _subscription;
  bool _closed = false;
  int _framesReceived = 0;
  Timer? _timeout;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> send(Uint8List frame) async {
    if (_closed) throw const TransportClosedException();
    try {
      _socket.add(frame);
    } on StateError {
      throw const TransportClosedException();
    }
  }

  @override
  Future<Uint8List> receive() {
    if (_inbox.isNotEmpty) {
      _receivedFrame();
      return Future.value(_inbox.removeFirst());
    }
    if (_closed) return Future.error(const TransportClosedException());
    final completer = Completer<Uint8List>();
    _waiting.add(completer);
    _armTimeout(_framesReceived == 0 ? firstFrameTimeout : idleFrameTimeout);
    return completer.future;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timeout?.cancel();
    await _subscription.cancel();
    for (final waiter in _waiting) {
      if (!waiter.isCompleted) waiter.completeError(const TransportClosedException());
    }
    _waiting.clear();
    try {
      await _socket.close();
    } on StateError {
      // Already closed by the peer.
    }
  }

  void _onMessage(dynamic data) {
    final bytes = data is List<int> ? Uint8List.fromList(data) : null;
    if (bytes == null) return;
    _framesReceived++;
    if (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete(bytes);
      _receivedFrame();
    } else {
      _inbox.add(bytes);
    }
  }

  void _onRemoteDone() {
    _closed = true;
    _timeout?.cancel();
    for (final waiter in _waiting) {
      if (!waiter.isCompleted) waiter.completeError(const TransportClosedException());
    }
    _waiting.clear();
  }

  void _receivedFrame() => _timeout?.cancel();

  void _armTimeout(Duration d) {
    _timeout?.cancel();
    _timeout = Timer(d, () {
      unawaited(close());
    });
  }
}
