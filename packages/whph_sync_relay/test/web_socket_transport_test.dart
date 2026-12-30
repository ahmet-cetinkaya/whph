import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

const _opBinary = 0x2;
const _opContinuation = 0x0;
const _opPing = 0x9;
const _opPong = 0xA;
const _pongFrameStart = 0x80 | _opPong;
const _closeProtocolError = 1002;
const _closePolicyViolation = 1008;
const _closeTooBig = 1009;
const _mask = [0x11, 0x22, 0x33, 0x44];

/// The documented number, not the constant: the tests must catch the cap growing.
const _documentedControlFrameCap = 4;

const _upgradeHead = 'GET /sync HTTP/1.1\r\n'
    'host: relay\r\n'
    'upgrade: WebSocket\r\n'
    'connection: keep-alive, Upgrade\r\n'
    'sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
    'sec-websocket-version: 13\r\n\r\n';

/// A masked client frame, as RFC 6455 requires from clients.
Uint8List _clientFrame(int opcode, List<int> payload, {bool fin = true}) {
  final out = BytesBuilder()..addByte((fin ? 0x80 : 0) | opcode);
  final length = payload.length;
  if (length < 126) {
    out.addByte(0x80 | length);
  } else if (length <= 0xFFFF) {
    out
      ..addByte(0x80 | 126)
      ..add([length >> 8, length & 0xFF]);
  } else {
    out
      ..addByte(0x80 | 127)
      ..add((ByteData(8)..setUint64(0, length)).buffer.asUint8List());
  }
  out.add(_mask);
  for (var i = 0; i < length; i++) {
    out.addByte(payload[i] ^ _mask[i & 3]);
  }
  return out.takeBytes();
}

/// [count] masked control frames of [opcode], each with a distinct payload.
List<int> _controlFrames(int opcode, int count) => [
      for (var i = 0; i < count; i++) ..._clientFrame(opcode, [i])
    ];

/// One relay-side transport and the raw client socket that opened it.
final class _Link {
  _Link(this.transport, this.client, this.received, this.clientDone, this.leftoverLength);

  final RelayWebSocketTransport? transport;
  final Socket client;

  /// Bytes the head reader got after the head, in the same read.
  final int leftoverLength;

  /// Every byte the client got from the relay, in order.
  final BytesBuilder received;
  final Future<void> clientDone;

  /// Bytes after the relay's `101` response.
  Uint8List get afterUpgrade {
    final bytes = received.toBytes();
    final text = latin1.decode(bytes);
    final end = text.indexOf('\r\n\r\n');
    return end < 0 ? Uint8List(0) : Uint8List.sublistView(bytes, end + 4);
  }

  /// The close code of the relay's close frame, or null when none arrived.
  int? get closeCode {
    final bytes = afterUpgrade;
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 0x88 && bytes[i + 1] == 2) return (bytes[i + 2] << 8) | bytes[i + 3];
    }
    return null;
  }
}

/// Waits until the client got the relay's whole response head.
Future<void> _untilResponseHead(_Link link) async {
  while (!latin1.decode(link.received.toBytes()).contains('\r\n\r\n')) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Waits until the client got [byte] from the relay after its `101` response.
Future<void> _untilReceivedAfterUpgrade(_Link link, int byte) async {
  while (!link.afterUpgrade.contains(byte)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final _servers = <ServerSocket>[];
final _clients = <Socket>[];

/// Opens a relay transport from a raw client that sends [head] and then
/// [afterHead] in the same TCP write, and [later] in a second write while the
/// relay waits [upgradeDelay] between reading the head and the upgrade. The
/// client reads unless [clientReads] is false.
Future<_Link> _connect({
  String head = _upgradeHead,
  List<int> afterHead = const [],
  List<int> later = const [],
  Duration upgradeDelay = Duration.zero,
  Duration handshakeDeadline = const Duration(seconds: 5),
  Duration idleFrameTimeout = const Duration(seconds: 5),
  bool clientReads = true,
}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  _servers.add(server);
  final accepted = Completer<RelayWebSocketTransport?>();
  var leftoverLength = 0;
  server.listen((socket) async {
    final subscription = socket.listen(null);
    final result = await readRequestHead(subscription);
    if (result is! RequestHeadReceived) {
      socket.destroy();
      return accepted.complete(null);
    }
    leftoverLength = result.leftover.length;
    await Future<void>.delayed(upgradeDelay);
    accepted.complete(await RelayWebSocketTransport.upgrade(
      socket,
      subscription,
      result.leftover,
      result.head,
      handshakeDeadline: handshakeDeadline,
      idleFrameTimeout: idleFrameTimeout,
    ));
  });
  final client = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
  _clients.add(client);
  client.done.ignore();
  final received = BytesBuilder();
  final done = Completer<void>();
  // An error is followed by done, which completes [done].
  if (clientReads) client.listen(received.add, onDone: done.complete, onError: (Object _) {});
  client.add([...latin1.encode(head), ...afterHead]);
  if (later.isNotEmpty) {
    await client.flush();
    await Future<void>.delayed(upgradeDelay ~/ 4);
    client.add(later);
  }
  final transport = await accepted.future;
  return _Link(transport, client, received, done.future, leftoverLength);
}

/// Receives until the transport closes.
Future<void> _receiveUntilClosed(RelayWebSocketTransport transport) async {
  try {
    while (true) {
      await transport.receive();
    }
  } on TransportClosedException {
    return;
  }
}

void main() {
  tearDown(() async {
    for (final client in _clients) {
      client.destroy();
    }
    for (final server in _servers) {
      await server.close();
    }
    _clients.clear();
    _servers.clear();
  });

  test('accepts an upgrade whose header values differ in case and delivers a frame sent with the head', () async {
    final link = await _connect(afterHead: _clientFrame(_opBinary, utf8.encode('hello')));

    final message = await link.transport!.receive();
    await _untilResponseHead(link);

    expect(link.leftoverLength, greaterThan(0), reason: 'the frame arrived with the head');
    expect(utf8.decode(message), 'hello');
    expect(latin1.decode(link.received.toBytes()), startsWith('HTTP/1.1 101 '));
  });

  test('delivers the frame sent with the head before one that waited in the socket', () async {
    final link = await _connect(
      afterHead: _clientFrame(_opBinary, [1]),
      later: _clientFrame(_opBinary, [2]),
      upgradeDelay: const Duration(milliseconds: 200),
    );

    expect(await link.transport!.receive(), [1]);
    expect(await link.transport!.receive(), [2]);
  });

  test('a client that resets the connection after the upgrade only closes its transport', () async {
    final link = await _connect(clientReads: false);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // The client never read the 101, so closing it sends a reset.
    link.client.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(link.transport!.isClosed, isTrue);
  });

  group('refuses with 400', () {
    final heads = {
      'a repeated key':
          _upgradeHead.replaceFirst('\r\n\r\n', '\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n'),
      'a body': _upgradeHead.replaceFirst('\r\n\r\n', '\r\ncontent-length: 5\r\n\r\n'),
      'a chunked body': _upgradeHead.replaceFirst('\r\n\r\n', '\r\ntransfer-encoding: chunked\r\n\r\n'),
      'another version': _upgradeHead.replaceFirst('version: 13', 'version: 8'),
      'a POST': _upgradeHead.replaceFirst('GET', 'POST'),
    };
    for (final MapEntry(key: name, value: head) in heads.entries) {
      test(name, () async {
        final link = await _connect(head: head);
        await link.clientDone;

        expect(link.transport, isNull);
        expect(latin1.decode(link.received.toBytes()), startsWith('HTTP/1.1 400 '));
      });
    }
  });

  group('before admission', () {
    test('a ping gets no pong', () async {
      final link = await _connect(afterHead: [
        ..._clientFrame(_opPing, [1, 2, 3]),
        ..._clientFrame(_opBinary, [9]),
      ]);

      expect(await link.transport!.receive(), [9]);
      await _untilResponseHead(link);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(link.afterUpgrade, isEmpty);
    });

    test('a fifth ping or pong closes the connection as a policy violation', () async {
      final atCap = await _connect(afterHead: [
        ..._controlFrames(_opPing, _documentedControlFrameCap),
        ..._clientFrame(_opBinary, [9]),
      ]);
      final overCapPings = await _connect(afterHead: _controlFrames(_opPing, _documentedControlFrameCap + 1));
      final overCapPongs = await _connect(afterHead: _controlFrames(_opPong, _documentedControlFrameCap + 1));

      expect(await atCap.transport!.receive(), [9]);
      await overCapPings.clientDone;
      await overCapPongs.clientDone;
      expect(atCap.transport!.isClosed, isFalse);
      expect(overCapPings.closeCode, _closePolicyViolation);
      expect(overCapPongs.closeCode, _closePolicyViolation);
    });

    test('the inbox holds one message', () async {
      // An unmasked frame is a protocol error, but only once it is parsed.
      final unmasked = [0x80 | _opBinary, 1, 3];
      final link = await _connect(afterHead: [
        ..._clientFrame(_opBinary, [1]),
        ..._clientFrame(_opBinary, [2]),
        ...unmasked,
      ]);

      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(link.transport!.isClosed, isFalse, reason: 'reading paused after the first message');
    });

    test('more than two handshake messages of buffered data close the connection', () async {
      final link = await _connect(afterHead: [
        for (var i = 0; i < 40; i++) ..._clientFrame(_opBinary, Uint8List(1024)),
      ]);

      await link.clientDone;
      expect(link.transport!.isClosed, isTrue);
      expect(link.closeCode, _closeTooBig);
    });

    test('a 9 KiB message closes the connection as too big', () async {
      final link = await _connect(afterHead: _clientFrame(_opBinary, Uint8List(9 * 1024)));

      await expectLater(link.transport!.receive(), throwsA(isA<TransportClosedException>()));
      await link.clientDone;
      expect(link.closeCode, _closeTooBig);
    });

    test('a fragmented message closes the connection', () async {
      final link = await _connect(afterHead: [
        ..._clientFrame(_opBinary, [1], fin: false),
        ..._clientFrame(_opContinuation, [2]),
      ]);

      await expectLater(link.transport!.receive(), throwsA(isA<TransportClosedException>()));
      await link.clientDone;
      expect(link.closeCode, _closeProtocolError);
    });

    test('frames do not extend the admission deadline', () async {
      const deadline = Duration(milliseconds: 400);
      const timerSlack = Duration(milliseconds: 50);
      final link = await _connect(handshakeDeadline: deadline);
      final started = Stopwatch()..start();
      final ticker = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => link.client.add(_clientFrame(_opBinary, [1])),
      );
      addTearDown(ticker.cancel);

      await _receiveUntilClosed(link.transport!);
      ticker.cancel();

      expect(started.elapsed, greaterThanOrEqualTo(deadline - timerSlack));
      expect(started.elapsed, lessThan(deadline * 2));
    });
  });

  group('after admission', () {
    test('pings beyond the pre-admission cap get a pong and keep the session open', () async {
      final link = await _connect();
      link.transport!.acknowledgeAdmission();

      link.client.add([
        ..._controlFrames(_opPing, _documentedControlFrameCap + 1),
        ..._clientFrame(_opBinary, [9]),
      ]);

      expect(await link.transport!.receive(), [9]);
      await _untilReceivedAfterUpgrade(link, _pongFrameStart);
      expect(link.transport!.isClosed, isFalse);
    });

    test('a 9 KiB message is delivered', () async {
      final link = await _connect();
      link.transport!.acknowledgeAdmission();

      link.client.add(_clientFrame(_opBinary, Uint8List(9 * 1024)));

      expect((await link.transport!.receive()).length, 9 * 1024);
    });

    test('a peer that stops reading is closed when a send stalls past the idle timeout', () async {
      const idle = Duration(milliseconds: 300);
      final link = await _connect(idleFrameTimeout: idle, clientReads: false);
      final transport = link.transport!..acknowledgeAdmission();
      // As in a session: a received frame cancels the idle timer, then the relay sends.
      link.client.add(_clientFrame(_opBinary, [1]));
      await transport.receive();
      final chunk = Uint8List(60 * 1024);
      var sent = 0;
      final stalledSend = Stopwatch();

      await expectLater(() async {
        while (true) {
          stalledSend
            ..reset()
            ..start();
          await transport.send(chunk);
          sent++;
        }
      }(), throwsA(isA<TransportClosedException>()));

      expect(transport.isClosed, isTrue);
      expect(sent, greaterThan(0), reason: 'sends succeed until the buffers are full');
      expect(stalledSend.elapsed, greaterThanOrEqualTo(idle), reason: 'the last send waited for the flush');
      expect(stalledSend.elapsed, lessThan(idle + const Duration(seconds: 5)));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
