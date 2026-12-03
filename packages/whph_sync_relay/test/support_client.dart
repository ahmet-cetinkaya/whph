import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';

/// Client end of a real WebSocket to the relay, as the PR-2 client will use it.
final class ClientWebSocketTransport implements ISyncTransport {
  ClientWebSocketTransport(this._socket) {
    _socket.listen(
      (data) {
        if (data is! List<int>) return;
        final bytes = Uint8List.fromList(data);
        if (_waiting.isNotEmpty) {
          _waiting.removeFirst().complete(bytes);
        } else {
          _inbox.add(bytes);
        }
      },
      onDone: _onDone,
      onError: (_) => _onDone(),
    );
  }

  final WebSocket _socket;
  final Queue<Uint8List> _inbox = Queue();
  final Queue<Completer<Uint8List>> _waiting = Queue();
  bool _closed = false;

  static Future<ClientWebSocketTransport> connect(int port) async =>
      ClientWebSocketTransport(await WebSocket.connect('ws://127.0.0.1:$port/sync'));

  WebSocket get socket => _socket;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> send(Uint8List frame) async {
    if (_closed) throw const TransportClosedException();
    _socket.add(frame);
  }

  @override
  Future<Uint8List> receive() {
    if (_inbox.isNotEmpty) return Future.value(_inbox.removeFirst());
    if (_closed) return Future.error(const TransportClosedException());
    final completer = Completer<Uint8List>();
    _waiting.add(completer);
    return completer.future;
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _socket.close();
  }

  void _onDone() {
    _closed = true;
    for (final waiter in _waiting) {
      if (!waiter.isCompleted) waiter.completeError(const TransportClosedException());
    }
    _waiting.clear();
  }
}

/// The relay's answer to the client's vector exchange: its registry message,
/// then its vector.
Future<VectorExchange> receiveVector(SecureChannel channel) async {
  final registry = await channel.receive();
  if (registry is! OriginRegistry) throw StateError('expected OriginRegistry, got ${registry.runtimeType}');
  return await channel.receive() as VectorExchange;
}
