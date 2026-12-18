import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:whph_sync_core/whph_sync_core.dart';

import 'http_request_head.dart';

/// Default relay timeouts (FR-103 hardening): a connection that is not
/// admitted in time, or a session that goes silent, is closed so one client
/// cannot hold a log slot or the shared session slot forever.
const defaultHandshakeDeadline = Duration(seconds: 10);
const defaultIdleFrameTimeout = Duration(seconds: 90);

/// Total lifetime of one connection, however active (FR-103: time-bounded).
const defaultSessionDeadline = Duration(minutes: 15);

/// Every relay-leg WebSocket message is one Noise message, so none may exceed
/// the Noise message limit. The frame header declares the length before any
/// payload is read, so an oversized message is refused without buffering it.
const maxRelayMessageBytes = noiseMaxMessageLength;

/// Inbound messages buffered while the session loop is busy; reading from the
/// socket pauses beyond this (backpressure).
const defaultMaxQueuedFrames = 16;

/// Before admission a peer has shown no token, so it gets far less: one
/// queued message, no fragments, and messages no larger than a Noise
/// handshake message needs (a few hundred bytes).
const preAdmissionMaxMessageBytes = 8 * 1024;
const _preAdmissionMaxQueuedFrames = 1;

/// Pings and pongs a peer may send before admission. Its client sends none,
/// so a stream of them is a peer keeping the relay busy without a token.
const _preAdmissionMaxControlFrames = 4;

/// Largest frame header: 2 bytes, an 8-byte length and a 4-byte mask.
const _maxFrameHeaderBytes = 14;

/// Bytes a peer may have buffered before admission. Its client sends one
/// handshake message and waits for the answer, so more than two of the
/// largest messages is a peer filling relay memory.
const _preAdmissionMaxBufferedBytes = 2 * (preAdmissionMaxMessageBytes + _maxFrameHeaderBytes);

const _webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const _webSocketVersion = '13';
const _webSocketKeyLength = 24;
const _opContinuation = 0x0;
const _opBinary = 0x2;
const _opClose = 0x8;
const _opPing = 0x9;
const _opPong = 0xA;
const _maxControlPayload = 125;
const _closeNormal = 1000;
const _closeProtocolError = 1002;
const _closePolicyViolation = 1008;
const _closeTooBig = 1009;
const _closeGrace = Duration(seconds: 5);
const _initialBufferBytes = 4096;

/// A drained reassembly buffer larger than this is replaced by a small one.
const _retainedBufferBytes = 256 * 1024;

/// [ISyncTransport] over one WebSocket the relay accepted, with a fixed
/// deadline for admission, an idle timeout after it, a total session
/// deadline, a per-message size bound checked from the frame header, and a
/// bounded inbox.
///
/// The server side of RFC 6455 is implemented here (binary messages only, no
/// extensions) because `dart:io`'s `WebSocket` buffers a whole message of any
/// size before handing it over, which an unauthenticated peer could use to
/// exhaust memory.
final class RelayWebSocketTransport implements ISyncTransport {
  RelayWebSocketTransport._(
    this._socket,
    this._subscription, {
    required Duration handshakeDeadline,
    required this.idleFrameTimeout,
    required Duration sessionDeadline,
    required this.maxMessageBytes,
    required this.maxQueuedFrames,
  }) {
    _subscription
      ..onData(_onData)
      ..onDone(_onRemoteDone)
      ..onError((Object _) => _onRemoteDone());
    _deadline = Timer(sessionDeadline, () => unawaited(close()));
    // Armed once and separate from the idle timer: frames sent before
    // admission never extend or cancel it.
    _admissionDeadline = Timer(handshakeDeadline, () => _closeNow(code: _closeNormal));
  }

  /// Completes the WebSocket upgrade that [head] asks for on [socket], whose
  /// bytes arrive through [subscription] after [leftover], and returns the
  /// transport. Answers `400`, closes the socket and returns null when [head]
  /// is not a valid upgrade.
  static Future<RelayWebSocketTransport?> upgrade(
    Socket socket,
    StreamSubscription<Uint8List> subscription,
    Uint8List leftover,
    RequestHead head, {
    Duration handshakeDeadline = defaultHandshakeDeadline,
    Duration idleFrameTimeout = defaultIdleFrameTimeout,
    Duration sessionDeadline = defaultSessionDeadline,
    int maxMessageBytes = maxRelayMessageBytes,
    int maxQueuedFrames = defaultMaxQueuedFrames,
  }) async {
    // A write error that no flush is waiting for lands only on done; the read
    // side reports the same failure and closes the connection.
    socket.done.ignore();
    if (!_isUpgradeRequest(head)) {
      await respondAndClose(socket, subscription, '400 Bad Request');
      return null;
    }
    final key = head.value('sec-websocket-key')!;
    final accepted = base64.encode(sha1.convert(utf8.encode('$key$_webSocketGuid')).bytes);
    socket
      ..setOption(SocketOption.tcpNoDelay, true)
      ..add(utf8.encode(
        'HTTP/1.1 101 Switching Protocols\r\n'
        'upgrade: websocket\r\n'
        'connection: Upgrade\r\n'
        'sec-websocket-accept: $accepted\r\n\r\n',
      ));
    final transport = RelayWebSocketTransport._(
      socket,
      subscription,
      handshakeDeadline: handshakeDeadline,
      idleFrameTimeout: idleFrameTimeout,
      sessionDeadline: sessionDeadline,
      maxMessageBytes: maxMessageBytes,
      maxQueuedFrames: maxQueuedFrames,
    );
    // Undo the head reader's pause first: the leftover is parsed in this same
    // turn, before any later socket data, and the transport's own pause (a
    // full inbox) then stays the only one.
    if (subscription.isPaused) subscription.resume();
    if (leftover.isNotEmpty) transport._onData(leftover);
    return transport;
  }

  /// A GET with exactly one key, version and upgrade field and no body: a
  /// repeated field or a body could be read differently by a proxy in front.
  static bool _isUpgradeRequest(RequestHead head) =>
      head.method == 'GET' &&
      _hasSingleValue(head, 'sec-websocket-key', (key) => key.length == _webSocketKeyLength) &&
      _hasSingleValue(head, 'sec-websocket-version', (version) => version == _webSocketVersion) &&
      _hasSingleValue(head, 'upgrade', (protocol) => protocol.toLowerCase() == 'websocket') &&
      _hasToken(head, 'connection', 'upgrade') &&
      head.values('transfer-encoding').isEmpty &&
      head.values('content-length').every((length) => length == '0');

  static bool _hasSingleValue(RequestHead head, String name, bool Function(String value) isValid) {
    final values = head.values(name);
    return values.length == 1 && isValid(values.single);
  }

  /// Whether the comma-separated field [name] lists the lower-case [token],
  /// in any case.
  static bool _hasToken(RequestHead head, String name, String token) =>
      head.values(name).expand((value) => value.split(',')).any((listed) => listed.trim().toLowerCase() == token);

  final Socket _socket;
  final Duration idleFrameTimeout;
  final int maxMessageBytes;
  final int maxQueuedFrames;

  final Queue<Uint8List> _inbox = Queue();
  final Queue<Completer<Uint8List>> _waiting = Queue();
  final StreamSubscription<Uint8List> _subscription;

  // Linear reassembly buffer (no per-TCP-chunk full copy)
  Uint8List _buffer = Uint8List(_initialBufferBytes);
  int _bufferLength = 0;
  int _bufferOffset = 0;

  BytesBuilder? _fragments;
  bool _closed = false;
  bool _paused = false;
  bool _pongPending = false;
  bool _admitted = false;
  int _controlFramesBeforeAdmission = 0;

  // Every write waits for the one before it: two overlapping flushes on one
  // socket throw, which would close a healthy session.
  Future<void> _writeChain = Future<void>.value();
  Timer? _timeout;
  Timer? _admissionDeadline;
  Timer? _deadline;
  final _socketDestroyed = Completer<void>();

  @override
  bool get isClosed => _closed;

  int get _messageLimit => _admitted ? maxMessageBytes : preAdmissionMaxMessageBytes;

  int get _queueLimit => _admitted ? maxQueuedFrames : _preAdmissionMaxQueuedFrames;

  /// Ends the admission deadline once the token check passed: from now on the
  /// idle timeout applies and the full message and inbox limits.
  void acknowledgeAdmission() {
    if (_closed) return;
    _admitted = true;
    _admissionDeadline?.cancel();
    _armTimeout(idleFrameTimeout);
    _resumeReading();
  }

  @override
  Future<void> send(Uint8List frame) async {
    if (_closed) throw const TransportClosedException();
    try {
      await _write(_encodeFrame(_opBinary, frame));
    } on Object {
      _closeNow(code: _closeNormal);
      throw const TransportClosedException();
    }
  }

  @override
  Future<Uint8List> receive() {
    if (_inbox.isNotEmpty) {
      final frame = _inbox.removeFirst();
      _resumeReading();
      return Future.value(frame);
    }
    if (_closed) return Future.error(const TransportClosedException());
    final completer = Completer<Uint8List>();
    _waiting.add(completer);
    if (_admitted) _armTimeout(idleFrameTimeout);
    return completer.future;
  }

  /// Sends a close frame and completes once the socket is destroyed: after
  /// the frame is flushed, or after a grace period.
  @override
  Future<void> close() {
    _closeNow(code: _closeNormal);
    return _socketDestroyed.future;
  }

  /// Drops the connection at once, without a close frame: for eviction and
  /// shutdown.
  void abort() => _onRemoteDone();

  // --- inbound parsing -------------------------------------------------------

  void _onData(Uint8List chunk) {
    if (_closed) return;
    final unconsumed = _bufferLength - _bufferOffset;
    if (!_admitted && unconsumed + chunk.length > _preAdmissionMaxBufferedBytes) {
      return _closeNow(code: _closeTooBig);
    }
    if (_bufferOffset > 0 && _bufferOffset > _buffer.length ~/ 2) {
      _buffer.setRange(0, unconsumed, _buffer, _bufferOffset);
      _bufferOffset = 0;
      _bufferLength = unconsumed;
    }
    if (_bufferLength + chunk.length > _buffer.length) {
      final newCapacity = (_buffer.length * 2 > _bufferLength + chunk.length)
          ? _buffer.length * 2
          : _bufferLength + chunk.length + 4096;
      final newBuffer = Uint8List(newCapacity);
      newBuffer.setRange(0, unconsumed, _buffer, _bufferOffset);
      _buffer = newBuffer;
      _bufferOffset = 0;
      _bufferLength = unconsumed;
    }
    _buffer.setRange(_bufferLength, _bufferLength + chunk.length, chunk);
    _bufferLength += chunk.length;
    _parse();
  }

  void _parse() {
    while (!_closed && (_bufferLength - _bufferOffset) >= 2) {
      if (_inbox.length >= _queueLimit) {
        _paused = true;
        _subscription.pause();
        return;
      }
      final header = _readHeader();
      if (header == null) return;
      final (frame, consumed) = header;
      final payload = Uint8List(frame.length);
      for (var i = 0; i < frame.length; i++) {
        payload[i] =
            _buffer[_bufferOffset + frame.payloadOffset + i] ^ _buffer[_bufferOffset + frame.maskOffset + (i & 3)];
      }
      _bufferOffset += consumed;
      if (_bufferOffset == _bufferLength) {
        _bufferOffset = 0;
        _bufferLength = 0;
        // One large read must not keep a large buffer for the whole session.
        if (_buffer.length > _retainedBufferBytes) _buffer = Uint8List(_initialBufferBytes);
      }
      _onFrame(frame.fin, frame.opcode, payload);
    }
  }

  /// Parses one complete frame header from the buffer, or null when more
  /// bytes are needed. Violations close the connection and return null.
  (_FrameHeader, int)? _readHeader() {
    final unconsumed = _bufferLength - _bufferOffset;
    final first = _buffer[_bufferOffset];
    final second = _buffer[_bufferOffset + 1];
    final fin = first & 0x80 != 0;
    final opcode = first & 0x0F;
    final masked = second & 0x80 != 0;
    var length = second & 0x7F;
    var offset = 2;
    // Reserved bits, unmasked client frames and control-frame misuse are
    // protocol errors (RFC 6455 section 5).
    if (first & 0x70 != 0 || !masked) return _fail(_closeProtocolError);
    if (length == 126) {
      if (unconsumed < 4) return null;
      length = (_buffer[_bufferOffset + 2] << 8) | _buffer[_bufferOffset + 3];
      if (length < 126) return _fail(_closeProtocolError); // Reject non-minimal length encodings
      offset = 4;
    } else if (length == 127) {
      if (unconsumed < 10) return null;
      final data = ByteData.sublistView(_buffer, _bufferOffset, _bufferOffset + 10);
      if (data.getUint32(2) != 0) return _fail(_closeTooBig);
      length = data.getUint32(6);
      if (length <= 0xFFFF) return _fail(_closeProtocolError); // Reject non-minimal length encodings
      offset = 10;
    }
    if (length > _messageLimit) return _fail(_closeTooBig);
    final isControl = opcode >= _opClose;
    if (isControl && (!fin || length > _maxControlPayload)) return _fail(_closeProtocolError);
    final end = offset + 4 + length;
    if (unconsumed < end) return null;
    return (_FrameHeader(fin, opcode, length, offset + 4, offset), end);
  }

  (_FrameHeader, int)? _fail(int code) {
    _closeNow(code: code);
    return null;
  }

  void _onFrame(bool fin, int opcode, Uint8List payload) {
    final isPingOrPong = opcode == _opPing || opcode == _opPong;
    if (!_admitted && isPingOrPong && ++_controlFramesBeforeAdmission > _preAdmissionMaxControlFrames) {
      return _closeNow(code: _closePolicyViolation);
    }
    switch (opcode) {
      case _opPing:
        // Before admission a pong would only help an unauthenticated peer keep the connection busy.
        if (_admitted) _writeControl(_opPong, payload);
      case _opPong:
        break;
      case _opClose:
        _closeNow(code: _closeNormal);
      case _opBinary:
        if (_fragments != null) return _closeNow(code: _closeProtocolError);
        if (fin) return _deliver(payload);
        if (!_admitted) return _closeNow(code: _closeProtocolError);
        _fragments = BytesBuilder(copy: false)..add(payload);
      case _opContinuation:
        final fragments = _fragments;
        if (fragments == null) return _closeNow(code: _closeProtocolError);
        fragments.add(payload);
        if (fragments.length > _messageLimit) return _closeNow(code: _closeTooBig);
        if (fin) {
          _fragments = null;
          _deliver(fragments.takeBytes());
        }
      default:
        // Text frames and reserved opcodes: the relay leg is binary only.
        _closeNow(code: _closeProtocolError);
    }
  }

  void _deliver(Uint8List message) {
    _timeout?.cancel();
    if (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete(message);
    } else {
      _inbox.add(message);
    }
  }

  void _resumeReading() {
    if (_paused && _inbox.length < _queueLimit) {
      _paused = false;
      _subscription.resume();
      _parse();
    }
  }

  // --- outbound --------------------------------------------------------------

  void _writeControl(int opcode, Uint8List payload) {
    if (opcode == _opPong) {
      if (_pongPending) return;
      _pongPending = true;
    }
    unawaited(_write(_encodeFrame(opcode, payload)).then((_) {
      if (opcode == _opPong) _pongPending = false;
    }).catchError((_) {
      if (opcode == _opPong) _pongPending = false;
      _closeNow(code: _closeNormal);
    }));
  }

  Future<void> _write(Uint8List bytes) {
    final written = _writeChain.then((_) async {
      _socket.add(bytes);
      // A peer that stops reading stalls the flush; it must not hold the connection open.
      await _socket.flush().timeout(idleFrameTimeout);
    });
    _writeChain = written.catchError((_) {});
    return written;
  }

  /// Server frames are never masked.
  static Uint8List _encodeFrame(int opcode, Uint8List payload) {
    final length = payload.length;
    final header = BytesBuilder(copy: false)..addByte(0x80 | opcode);
    if (length < 126) {
      header.addByte(length);
    } else if (length <= 0xFFFF) {
      header
        ..addByte(126)
        ..add([length >> 8, length & 0xFF]);
    } else {
      final extended = ByteData(8)..setUint64(0, length);
      header
        ..addByte(127)
        ..add(extended.buffer.asUint8List());
    }
    return (header..add(payload)).takeBytes();
  }

  // --- lifecycle -------------------------------------------------------------

  void _onRemoteDone() {
    _closed = true;
    _timeout?.cancel();
    _admissionDeadline?.cancel();
    _deadline?.cancel();
    _failWaiters();
    _destroySocket();
  }

  void _destroySocket() {
    _socket.destroy();
    if (!_socketDestroyed.isCompleted) _socketDestroyed.complete();
  }

  void _closeNow({required int code}) {
    if (_closed) return;
    _closed = true;
    _timeout?.cancel();
    _admissionDeadline?.cancel();
    _deadline?.cancel();
    _failWaiters();
    // A peer that stops reading must not keep the socket open: destroy after a
    // grace period whether or not the close frame was flushed.
    final grace = Timer(_closeGrace, _destroySocket);
    unawaited(_write(_encodeFrame(_opClose, Uint8List.fromList([code >> 8, code & 0xFF])))
        .catchError((_) {})
        .whenComplete(() {
      grace.cancel();
      _destroySocket();
    }));
    unawaited(_subscription.cancel());
  }

  void _failWaiters() {
    for (final waiter in _waiting) {
      if (!waiter.isCompleted) waiter.completeError(const TransportClosedException());
    }
    _waiting.clear();
  }

  void _armTimeout(Duration d) {
    _timeout?.cancel();
    _timeout = Timer(d, () => _closeNow(code: _closeNormal));
  }
}

final class _FrameHeader {
  const _FrameHeader(this.fin, this.opcode, this.length, this.payloadOffset, this.maskOffset);

  final bool fin;
  final int opcode;
  final int length;
  final int payloadOffset;
  final int maskOffset;
}
