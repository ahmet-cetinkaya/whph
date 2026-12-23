import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support_client.dart';

/// A raw TCP client of the relay that records every byte it gets back.
final class _RawClient {
  _RawClient._(this.socket);

  final Socket socket;
  final _received = BytesBuilder();
  final _closed = Completer<void>();

  /// Opens a connection to [port], from [from] when given, and sends [head].
  static Future<_RawClient> open(int port, String head, {InternetAddress? from}) async {
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port, sourceAddress: from);
    socket.done.ignore();
    final client = _RawClient._(socket);
    // An error is followed by done.
    socket.listen(client._received.add, onDone: client._closed.complete, onError: (Object _) {});
    socket.add(latin1.encode(head));
    return client;
  }

  String get text => latin1.decode(_received.toBytes());
  bool get isClosed => _closed.isCompleted;
  Future<void> get closed => _closed.future;

  /// The first line of the relay's answer, or an empty string when the relay
  /// closed the connection without one.
  Future<String> statusLine() async {
    while (!text.contains('\r\n') && !isClosed) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final end = text.indexOf('\r\n');
    return end < 0 ? '' : text.substring(0, end);
  }
}

/// A client on a slow link: every send waits [delay] first, as one network
/// round trip would.
final class _SlowLink implements ISyncTransport {
  _SlowLink(this._inner, this.delay);

  final ISyncTransport _inner;
  final Duration delay;

  @override
  bool get isClosed => _inner.isClosed;

  @override
  Future<void> send(Uint8List frame) async {
    await Future<void>.delayed(delay);
    await _inner.send(frame);
  }

  @override
  Future<Uint8List> receive() => _inner.receive();

  @override
  Future<void> close() => _inner.close();
}

const _linuxSocketLevel = 1;
const _linuxLingerOption = 13;
const _linuxReceiveBufferOption = 8;

/// Makes [socket] send a reset instead of a normal close when destroyed.
void _resetOnClose(Socket socket) => socket
    .setRawOption(RawSocketOption(_linuxSocketLevel, _linuxLingerOption, Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0])));

/// Runs [attempt] up to twice: a flood may evict a client before its head is read.
Future<T> _withinTwoAttempts<T>(Future<T> Function() attempt) async {
  try {
    return await attempt();
  } on Object {
    return attempt();
  }
}

/// Loopback limits with a group dormant a moment after its last activity, so a
/// sweep has a write due without waiting 30 days.
const _dormantAtOnce = RelayConfig(
  dormantAfter: Duration(milliseconds: 1),
  minSecondsBetweenHandshakesPerSource: 0,
  maxAcceptsPerSourcePer10s: _loopbackAccepts,
  maxPendingPerSource: _loopbackPending,
  maxConnectionsPerSource: _loopbackSessions,
);

/// Root writes into a read-only directory, so permission tests cannot run as root.
final _runsAsRoot = Process.runSync('id', ['-u']).stdout.toString().trim() == '0';

const _procTcpTables = ['/proc/net/tcp', '/proc/net/tcp6'];
const _closedSocketInode = '0';
const _socketCloseTimeout = Duration(seconds: 10);
const _socketPollInterval = Duration(milliseconds: 50);

/// Sockets on [port] on this host that a process still holds open: listening
/// or connected. A socket its process closed shows inode 0. Test files run
/// in parallel in one process, so this counts the relay's sockets only, where
/// a file-descriptor count would not.
int _openSocketsOnPort(int port) {
  var count = 0;
  for (final table in _procTcpTables.map(File.new).where((file) => file.existsSync())) {
    for (final line in table.readAsLinesSync().skip(1)) {
      final fields = line.trim().split(RegExp(r'\s+'));
      final localPort = int.parse(fields[1].split(':').last, radix: 16);
      if (localPort == port && fields[9] != _closedSocketInode) count++;
    }
  }
  return count;
}

const _healthRequest = 'GET /health HTTP/1.1\r\nHost: relay\r\n\r\n';
const _notFoundRequest = 'GET /x HTTP/1.1\r\nHost: relay\r\n\r\n';

const upgradeRequestText = 'GET /sync HTTP/1.1\r\n'
    'Host: 127.0.0.1\r\n'
    'Upgrade: websocket\r\n'
    'Connection: Upgrade\r\n'
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
    'Sec-WebSocket-Version: 13\r\n\r\n';

/// An upgrade request that a proxy forwarded for [client].
String upgradeRequestFrom(String client) =>
    upgradeRequestText.replaceFirst('\r\n\r\n', '\r\nX-Forwarded-For: $client\r\n\r\n');

/// Every test client connects from 127.0.0.1, so tests that are not about the
/// per-source limits raise them to the global ones.
const _loopbackAccepts = 1000;
const _loopbackPending = 64;
const _loopbackSessions = 16;

/// Runs the real `RelayServer` over real WebSockets: the path the unit tests
/// bypass. Every client is a PR-2-style initiator: Noise `XX`, relay static
/// pinned, token appended to `Hello`.
void main() {
  late Directory tempDir;
  late RelayServer relay;
  late List<String> logLines;
  final memberKeys = <String, X25519KeyPair>{};
  const tokenHex = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  final relayKeyBytes = Uint8List.fromList(List.filled(32, 3));

  Uint8List hex(String s) =>
      Uint8List.fromList([for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)]);

  String toHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  Future<void> startRelay({
    RelayConfig config = const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      maxPendingPerSource: _loopbackPending,
      maxConnectionsPerSource: _loopbackSessions,
    ),
    Set<String> tokens = const {tokenHex},
  }) async {
    relay = RelayServer(
      credentials: RelayCredentials(staticKeyHex: toHex(relayKeyBytes), tokens: tokens),
      stateDirectory: Directory('${tempDir.path}/state'),
      config: config,
      port: 0,
      bindAddress: InternetAddress.loopbackIPv4,
      log: logLines.add,
    );
    await relay.start();
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('whph-relay-e2e-');
    logLines = [];
    memberKeys.clear();
  });

  tearDown(() async {
    await relay.stop();
    await tempDir.delete(recursive: true);
  });

  Future<SecureChannel> connect(
    String memberId, {
    Uint8List? token,
    X25519KeyPair? key,
    String? forwardedFor,
    Duration sendDelay = Duration.zero,
    TypeMatcher<SyncMessage> answer = const TypeMatcher<HelloAck>(),
  }) async {
    final relayKey = await X25519KeyPair.fromPrivateKey(relayKeyBytes);
    final webSocket = ClientWebSocketTransport(await WebSocket.connect(
      'ws://127.0.0.1:${relay.boundPort}/sync',
      headers: {if (forwardedFor != null) 'X-Forwarded-For': forwardedFor},
    ));
    final transport = sendDelay == Duration.zero ? webSocket : _SlowLink(webSocket, sendDelay);
    final hello = SyncCodec.encode(Hello.current(appVersion: 't', memberId: memberId, deviceName: 'd', wallMs: 0));
    final (channel, _) = await SecureChannel.handshake(
      transport: transport,
      initiator: true,
      staticKey: key ?? (memberKeys[memberId] ??= await X25519KeyPair.generate()),
      acceptRemoteStatic: (pub) => constantTimeEquals(pub, relayKey.publicKey),
      hello: Uint8List.fromList([...hello, ...(token ?? hex(tokenHex))]),
    );
    expect(await channel.receive(), answer);
    return channel;
  }

  Future<void> sendRegistryAndVector(SecureChannel channel, {Map<OriginId, int>? vector}) async {
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: vector ?? {}));
    await receiveVector(channel);
  }

  ChangeEnvelope envelope(OriginId origin, int seq, String node) => ChangeEnvelope(
        tbl: 'task',
        pk: 'row-$seq',
        col: 'title',
        hlc: Hlc.pack(1000, 1),
        node: node,
        origin: origin,
        originSeq: seq,
        epoch: EpochId(1, 'creator'),
        nonce: List.filled(24, 1),
        ciphertext: List.filled(64, 9),
      );

  OriginManifest manifestOver(OriginId origin, int from, int to) =>
      OriginManifest(origin: origin, fromSeq: from, toSeq: to, hashes: [Uint8List(32)], sig: Uint8List(64));

  Directory groupDir() => Directory('${tempDir.path}/state').listSync().whereType<Directory>().single;

  test('A pushes, B receives, A does not get its own data back', () async {
    await startRelay();
    final channelB0 = await connect('B');
    await sendRegistryAndVector(channelB0);
    await channelB0.close();

    final origin = OriginId(Uint8List.fromList(List.filled(16, 2)));
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await channelA.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      manifests: [manifestOver(origin, 0, 1)],
      envelopes: [envelope(origin, 1, 'A')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await channelA.close();

    final channelB = await connect('B');
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    await receiveVector(channelB);
    final batch = await channelB.receive() as ChangeBatchMessage;
    expect(batch.envelopes.single.originSeq, 1);
    expect(batch.envelopes.single.node, 'A');
    await channelB.send(BatchAck(batch.batchId));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await channelB.close();

    // A reconnects: A authored it, so A never gets its own data back.
    final channelA2 = await connect('A');
    await channelA2.send(OriginRegistry(const []));
    await channelA2.send(VectorExchange(vector: {}));
    final vector = await receiveVector(channelA2);
    expect(vector.vector[origin], 1, reason: 'relay vector reports top');
    await channelA2.close();
  });

  test('a wrong token is refused before any sync traffic', () async {
    await startRelay();
    await expectLater(connect('A', token: Uint8List(32)), throwsA(anything));
    expect(logLines, contains('refused reason=auth-failed'));
  });

  test('a second static claiming a pinned member id is refused, also after a restart', () async {
    await startRelay();
    final first = await connect('A');
    await first.close();
    await relay.stop();
    await startRelay();
    memberKeys.clear();
    await expectLater(connect('A'), throwsA(anything), reason: 'different static must not take over A');
    expect(logLines, contains('refused reason=pin-mismatch'));
  });

  test('a client that upgrades and stays silent holds only a pending slot until the handshake deadline', () async {
    const deadline = Duration(seconds: 2);
    await startRelay(
        config: const RelayConfig(
      maxConcurrentConnections: 1,
      maxConnectionsPerSource: 1,
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      handshakeDeadline: deadline,
    ));
    final silent = await _RawClient.open(relay.boundPort!, upgradeRequestText);
    expect(await silent.statusLine(), startsWith('HTTP/1.1 101 '));
    final started = Stopwatch()..start();

    final member = await connect('A');

    expect(silent.isClosed, isFalse, reason: 'the silent client still holds its pending slot');
    expect(relay.memberSessions, 1, reason: 'the one member slot went to the token holder');
    await member.close();
    await silent.closed.timeout(deadline * 2);
    expect(started.elapsed, lessThan(deadline + const Duration(seconds: 1)));
  });

  test('a member that stops answering is closed after the idle timeout and frees its slot', () async {
    const idle = Duration(milliseconds: 300);
    await startRelay(
        config: const RelayConfig(
      maxConcurrentConnections: 1,
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      idleFrameTimeout: idle,
    ));
    final stalled = await connect('A');
    await stalled.send(OriginRegistry(const []));
    await stalled.send(VectorExchange(vector: {}));
    expect(relay.memberSessions, 1);
    final started = Stopwatch()..start();

    while (relay.memberSessions > 0 && started.elapsed < idle + const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(relay.memberSessions, 0, reason: 'closed within the idle timeout plus 5 s');
    final next = await connect('B');
    expect(relay.memberSessions, 1, reason: 'the slot is free again');
    await next.close();
  });

  test(
      'a flood of pending connections keeps no member out, even on a slow link, takes no member slot and leaves '
      '/health up', () async {
    await startRelay(config: RelayConfig(trustedProxies: ProxyRange.parseList('127.0.0.1')));
    final floodSockets = <Socket>{};
    var flooding = true;
    // A head that never ends holds a pending slot until the relay gives up on it.
    Future<void> floodFrom(String source) async {
      final partialHead = upgradeRequestFrom(source).replaceFirst('\r\n\r\n', '\r\n');
      while (flooding) {
        try {
          final client = await _RawClient.open(relay.boundPort!, partialHead);
          floodSockets.add(client.socket);
          await client.closed;
          floodSockets.remove(client.socket);
        } on SocketException {
          return;
        }
      }
    }

    // Two at a time from each of 64 sources: twice what the pending pool holds.
    final flood = [
      for (var i = 1; i <= 64; i++) ...[floodFrom('198.18.0.$i'), floodFrom('198.18.0.$i')],
    ];
    // Upgraded clients that never send a token: they pass every check before the token one.
    final silent = [
      for (var i = 1; i <= 10; i++) await _RawClient.open(relay.boundPort!, upgradeRequestFrom('198.19.0.$i')),
    ];
    var mostSessions = 0;
    var mostPending = 0;
    final sampler = Timer.periodic(const Duration(milliseconds: 5), (_) {
      mostSessions = max(mostSessions, relay.memberSessions);
      mostPending = max(mostPending, relay.pendingConnections);
    });
    addTearDown(sampler.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 500));

    SecureChannel? member;
    for (var attempt = 1; member == null && attempt <= 2; attempt++) {
      try {
        member = await connect('A', forwardedFor: '203.0.113.$attempt');
      } on Object {
        // Evicted or refused: the next attempt comes from another address.
      }
    }
    expect(member, isNotNull, reason: 'a token holder completes a session within 2 attempts');
    await sendRegistryAndVector(member!);
    await member.close();
    var slowAttempt = 0;
    final slowMember = await _withinTwoAttempts(() => connect(
          'B',
          forwardedFor: '203.0.113.${10 + ++slowAttempt}',
          sendDelay: const Duration(milliseconds: 300),
        ));
    await slowMember.close();
    final healthStatus = await _withinTwoAttempts(() async {
      final status = await (await _RawClient.open(relay.boundPort!, _healthRequest)).statusLine();
      if (status.isEmpty) throw StateError('closed before an answer');
      return status;
    });
    expect(healthStatus, 'HTTP/1.1 200 OK');

    flooding = false;
    var floodEnded = false;
    unawaited(Future.wait(flood).then((_) => floodEnded = true));
    while (!floodEnded) {
      for (final socket in [...floodSockets]) {
        socket.destroy();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    sampler.cancel();
    for (final client in silent) {
      client.socket.destroy();
    }
    expect(logLines, contains('refused reason=evicted'), reason: 'the flood filled the pending pool');
    expect(mostPending, lessThanOrEqualTo(64));
    expect(mostSessions, lessThanOrEqualTo(1), reason: 'upgraded clients without a token never take a member slot');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a token holder whose group already has 4 sessions is told the relay is busy', () async {
    await startRelay();
    final open = [
      for (final member in ['A', 'B', 'C', 'D']) await connect(member)
    ];

    final refused = await connect('E', answer: isA<Busy>());

    await expectLater(refused.receive(), throwsA(isA<TransportClosedException>()));
    expect(logLines, contains('refused reason=connection-limit'));
    for (final channel in open) {
      await channel.close();
    }
  });

  test('a third pending connection from one address is refused and evicts nothing', () async {
    await startRelay(
        config: const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      maxPendingConnections: 3,
    ));
    final port = relay.boundPort!;
    final kept = [
      await _RawClient.open(port, upgradeRequestText),
      await _RawClient.open(port, upgradeRequestText),
      await _RawClient.open(port, upgradeRequestText, from: InternetAddress('127.0.0.2')),
    ];
    for (final client in kept) {
      expect(await client.statusLine(), startsWith('HTTP/1.1 101 '));
    }

    final third = await _RawClient.open(port, upgradeRequestText);

    await third.closed.timeout(const Duration(seconds: 3));
    expect(logLines, contains('refused reason=pending-limit'));
    expect(kept.where((client) => client.isClosed), isEmpty);
    expect(relay.pendingConnections, 3);
  }, skip: Platform.isLinux ? false : 'needs 127.0.0.2 on the loopback interface');

  test('behind a trusted proxy the pending cap counts the forwarded client', () async {
    await startRelay(
        config: RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      trustedProxies: ProxyRange.parseList('127.0.0.1'),
    ));
    final port = relay.boundPort!;
    final kept = [
      await _RawClient.open(port, upgradeRequestFrom('198.51.100.1')),
      await _RawClient.open(port, upgradeRequestFrom('198.51.100.1')),
      await _RawClient.open(port, upgradeRequestFrom('198.51.100.2')),
    ];
    for (final client in kept) {
      expect(await client.statusLine(), startsWith('HTTP/1.1 101 '));
    }

    final third = await _RawClient.open(port, upgradeRequestFrom('198.51.100.1'));

    expect(await third.statusLine(), startsWith('HTTP/1.1 503 '));
    expect(logLines, contains('refused reason=pending-limit'));
    expect(kept.where((client) => client.isClosed), isEmpty);
    expect(relay.pendingConnections, 3);
  });

  test('a refused handshake does not move the pacing window, and a passing one does', () async {
    await startRelay(
        config: const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 1,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      maxPendingPerSource: _loopbackPending,
    ));
    Future<String> attempt() async {
      final client = await _RawClient.open(relay.boundPort!, upgradeRequestText);
      final status = await client.statusLine();
      client.socket.destroy();
      return status;
    }

    expect(await attempt(), startsWith('HTTP/1.1 101 '));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(await attempt(), startsWith('HTTP/1.1 429 '));
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(await attempt(), startsWith('HTTP/1.1 101 '), reason: 'the refused attempt did not restart the wait');
    expect(await attempt(), startsWith('HTTP/1.1 429 '), reason: 'the passing attempt did');
  });

  test('more than 40 handshakes at once from distinct sources get handshake-rate', () async {
    await startRelay(
        config: RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      trustedProxies: ProxyRange.parseList('127.0.0.1'),
    ));
    final clients = await Future.wait([
      for (var i = 1; i <= 50; i++) _RawClient.open(relay.boundPort!, upgradeRequestFrom('198.51.100.$i')),
    ]);

    final statuses = await Future.wait([for (final client in clients) client.statusLine()]);

    expect(statuses.where((status) => status.startsWith('HTTP/1.1 503 ')), isNotEmpty);
    expect(logLines, contains('refused reason=handshake-rate'));
  });

  test('256 /56 prefixes inside one /48 pass pacing at most once per window', () async {
    await startRelay(
        config: RelayConfig(
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      maxPendingPerSource: _loopbackPending,
      trustedProxies: ProxyRange.parseList('127.0.0.1'),
    ));
    var passed = 0;
    for (var i = 0; i < 256; i++) {
      final client =
          await _RawClient.open(relay.boundPort!, upgradeRequestFrom('2001:db8:1:${i.toRadixString(16)}00::1'));
      if ((await client.statusLine()).startsWith('HTTP/1.1 101 ')) passed++;
      client.socket.destroy();
    }

    expect(passed, 1);
  });

  test('the accept rate counts IPv6 peers by their /48', () {
    final limit = SourceRateLimit(limit: 8, window: const Duration(seconds: 10), maxTrackedSources: 4096);

    final accepted = [
      for (var i = 1; i <= 9; i++) limit.tryAcquire(sourceKeyOf('2001:db8:5:$i::$i', pendingSourcePrefixBits)),
    ];

    expect(accepted, [...List.filled(8, true), false]);
  });

  test('a ninth connection within 10 s from one address is refused', () async {
    await startRelay(
        config: const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      maxPendingPerSource: _loopbackPending,
    ));
    for (var i = 0; i < 8; i++) {
      final client = await _RawClient.open(relay.boundPort!, _healthRequest);
      expect(await client.statusLine(), 'HTTP/1.1 200 OK');
    }

    final ninth = await _RawClient.open(relay.boundPort!, _healthRequest);

    await ninth.closed.timeout(const Duration(seconds: 3));
    expect(logLines, contains('refused reason=accept-rate'));
  });

  test('stop closes every connection and leaves no socket open', () async {
    if (!File(_procTcpTables.first).existsSync()) return markTestSkipped('needs /proc/net/tcp');
    await startRelay();
    final port = relay.boundPort!;
    final clients = [
      await _RawClient.open(port, 'GET /sync HTTP/1.1\r\n'),
      await _RawClient.open(port, upgradeRequestText),
    ];
    final member = await connect('A');
    expect(_openSocketsOnPort(port), greaterThan(3), reason: 'the listener and three connections');

    await relay.stop();

    for (final client in clients) {
      await client.closed.timeout(const Duration(seconds: 3));
      client.socket.destroy();
    }
    await expectLater(member.receive(), throwsA(anything));
    await member.close();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(relay.pendingConnections, 0);
    expect(relay.memberSessions, 0);
    expect(_openSocketsOnPort(port), 0);
  });

  test('clients that reset in the middle of a head or of a refusal leave the relay serving', () async {
    await startRelay();
    final port = relay.boundPort!;
    Future<void> sendAndReset(String bytes, Duration wait) async {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      socket.done.ignore();
      _resetOnClose(socket);
      socket.add(latin1.encode(bytes));
      await socket.flush();
      await Future<void>.delayed(wait);
      socket.destroy();
    }

    for (var i = 0; i < 20; i++) {
      final wait = Duration(milliseconds: i % 4);
      await sendAndReset('GET /sync HTTP/1.1\r\nHost: re', wait);
      await sendAndReset('GET /x HTTP/1.1\r\nHost: relay\r\n\r\n', wait);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final health = await _RawClient.open(port, _healthRequest);
    expect(await health.statusLine(), 'HTTP/1.1 200 OK');
  }, skip: Platform.isLinux ? false : 'sets a Linux socket option to send a reset');

  test('a socket error while the head is read is logged', () async {
    await startRelay();
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, relay.boundPort!);
    socket.done.ignore();
    _resetOnClose(socket);
    socket.add(latin1.encode('GET /sync HTTP/1.1\r\n'));
    await socket.flush();
    // The relay must be reading the head when the reset arrives.
    while (relay.pendingConnections == 0) {
      await Future<void>.delayed(_socketPollInterval);
    }
    socket.destroy();
    while (relay.pendingConnections > 0) {
      await Future<void>.delayed(_socketPollInterval);
    }

    expect(logLines, contains('refused reason=head-socket-error'));
  }, skip: Platform.isLinux ? false : 'sets a Linux socket option to send a reset');

  test('socket buffers are limited to what the relay asked for', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    addTearDown(socket.destroy);

    limitSocketBuffers(socket, pendingSocketBufferBytes);

    final raw = socket.getRawOption(RawSocketOption(_linuxSocketLevel, _linuxReceiveBufferOption, Uint8List(4)));
    final receiveBuffer = ByteData.sublistView(raw).getInt32(0, Endian.host);
    // Linux doubles the value it was given.
    expect(receiveBuffer, inInclusiveRange(pendingSocketBufferBytes, 2 * pendingSocketBufferBytes));
  }, skip: Platform.isLinux ? false : 'reads a Linux socket option');

  test('/health answers 200 and closes the connection; another path answers 404', () async {
    await startRelay();
    final health = await _RawClient.open(relay.boundPort!, _healthRequest);
    await health.closed.timeout(const Duration(seconds: 3));
    final other = await _RawClient.open(relay.boundPort!, _notFoundRequest);

    expect(health.text, startsWith('HTTP/1.1 200 OK\r\n'));
    expect(health.text.toLowerCase(), contains('connection: close'));
    expect(await other.statusLine(), 'HTTP/1.1 404 Not Found');
  });

  test('a head that never ends is refused once the client sent at most 8 KiB and one step more', () async {
    // The documented limit, not the constant: the test must catch the constant growing.
    const headLimit = 8 * 1024;
    const step = 4 * 1024;
    const maxSteps = 32;
    // Long enough that a loaded machine sees the close before the next step,
    // short enough that 4 steps fit in the 2 s head timeout.
    const settle = Duration(milliseconds: 500);
    // One header line of exactly [step] bytes: the head grows by one step per write and never ends.
    const linePrefix = 'x-filler: ';
    final headerLine = latin1.encode('$linePrefix${'a' * (step - linePrefix.length - 2)}\r\n');
    await startRelay();
    final client = await _RawClient.open(relay.boundPort!, 'GET /sync HTTP/1.1\r\n');

    // Loopback buffers take a whole 1 MiB write, so the test waits for the
    // relay to close after each step instead of waiting for a write to fail.
    var sentBytes = 0;
    for (var steps = 0; steps < maxSteps && !client.isClosed; steps++) {
      client.socket.add(headerLine);
      sentBytes += step;
      await client.closed.timeout(settle, onTimeout: () {});
    }

    expect(client.isClosed, isTrue);
    expect(sentBytes, lessThanOrEqualTo(headLimit + step));
    expect(await client.statusLine(), 'HTTP/1.1 431 Request Header Fields Too Large');
  });

  test('1000 refusals of one reason write the first line at once and one summary', () async {
    const requests = 1000;
    const batch = 50;
    await startRelay(config: const RelayConfig(maxAcceptsPerSourcePer10s: requests, maxPendingPerSource: batch));
    for (var sent = 0; sent < requests; sent += batch) {
      final clients = await Future.wait([
        for (var i = 0; i < batch; i++) _RawClient.open(relay.boundPort!, _notFoundRequest),
      ]);
      for (final client in clients) {
        expect(await client.statusLine(), 'HTTP/1.1 404 Not Found');
      }
    }
    Iterable<String> notFoundLines() => logLines.where((line) => line.startsWith('refused reason=not-found'));

    expect(notFoundLines(), ['refused reason=not-found']);

    await relay.stop();
    expect(notFoundLines(), ['refused reason=not-found', 'refused reason=not-found suppressed=999 window=60s']);
  });

  test('an unreadable index takes out only its own group, and one over a range cap loads with a log line', () async {
    void writeIndex(String group, List<List<int>> covered) {
      final dir = Directory('${tempDir.path}/state/$group')..createSync(recursive: true);
      File('${dir.path}/index.json').writeAsStringSync(jsonEncode({
        '02' * 16: {'covered': covered, 'lost': []}
      }));
    }

    writeIndex('unordered', [
      [5, 6],
      [1, 2]
    ]);
    writeIndex('over-cap', [
      [1, 1],
      [3, 3]
    ]);
    await startRelay(config: const RelayConfig(maxRangesPerSeqSet: 1));

    await (await connect('A')).close();

    expect(logLines, containsAll(['group-unreadable type=StateError', 'index-over-cap']));
  });

  test('a member beyond the group member cap is refused', () async {
    await startRelay(
        config: const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      memberCountLimit: 1,
    ));
    final first = await connect('A');
    await first.close();

    await expectLater(connect('B'), throwsA(anything));

    expect(logLines, contains('refused reason=member-cap'));
  });

  test('a Hello that does not decode is refused', () async {
    await startRelay();
    final transport = await ClientWebSocketTransport.connect(relay.boundPort!);
    final (channel, _) = await SecureChannel.handshake(
      transport: transport,
      initiator: true,
      staticKey: await X25519KeyPair.generate(),
      acceptRemoteStatic: (_) => true,
      hello: Uint8List.fromList([...List.filled(8, 0xFF), ...hex(tokenHex)]),
    );

    await expectLater(channel.receive(), throwsA(anything));

    expect(logLines, contains('refused reason=bad-hello'));
  });

  test('an oversized frame before the handshake closes the connection', () async {
    await startRelay();
    final socket = await WebSocket.connect('ws://127.0.0.1:${relay.boundPort}/sync');
    final closed = Completer<void>();
    socket.listen((_) {}, onDone: closed.complete, onError: (_) => closed.complete());
    socket.add(Uint8List(maxRelayMessageBytes + 1));
    await closed.future.timeout(const Duration(seconds: 3));
  });

  test('a session is closed at its total deadline even while active ', () async {
    await startRelay(
        config: const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      sessionDeadline: Duration(milliseconds: 600),
    ));
    final channel = await connect('A');
    await expectLater(channel.receive(), throwsA(isA<TransportClosedException>()));
  });

  test('state directory is owner-only and group names do not leak the token', () async {
    await startRelay();
    final channel = await connect('A');
    await channel.close();
    if (!Platform.isWindows) {
      expect(Directory('${tempDir.path}/state').statSync().mode & 0x1FF, 0x1C0);
      expect(groupDir().statSync().mode & 0x1FF, 0x1C0);
    }
    expect(groupDir().path, isNot(contains(tokenHex.substring(0, 12))));
  });

  /// Pushes [seqs] of [origin] as one batch declaring `(0, to]` (holes allowed).
  Future<void> push(SecureChannel channel, OriginId origin, List<int> seqs, {required String node, int? to}) async {
    final top = to ?? seqs.last;
    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, top)]
      },
      manifests: [manifestOver(origin, seqs.first - 1, seqs.last)],
      envelopes: [for (final seq in seqs) envelope(origin, seq, node)],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  /// Receives and acks batches until the relay is quiet; returns them.
  Future<List<ChangeBatchMessage>> drainBatches(SecureChannel channel) async {
    final received = <ChangeBatchMessage>[];
    try {
      while (true) {
        final message = await channel.receive().timeout(const Duration(milliseconds: 400));
        if (message is! ChangeBatchMessage) continue;
        received.add(message);
        await channel.send(BatchAck(message.batchId));
      }
    } on TimeoutException {
      return received;
    }
  }

  /// Receives and acks batches until the relay is quiet; returns what it sent.
  Future<List<ChangeEnvelope>> drain(SecureChannel channel) async =>
      [for (final batch in await drainBatches(channel)) ...batch.envelopes];

  /// Opens a session and returns the relay's vector, then drains its batches.
  Future<(Map<OriginId, int>, List<ChangeEnvelope>)> sync(String member, {Map<OriginId, int>? vector}) async {
    final channel = await connect(member);
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: vector ?? {}));
    final relayVector = (await receiveVector(channel)).vector;
    final received = await drain(channel);
    await channel.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return (relayVector, received);
  }

  OriginId originOf(int byte) => OriginId(Uint8List.fromList(List.filled(16, byte)));

  test('stopping the relay writes the cursors of the sessions it cuts off', () async {
    await startRelay();
    final origin = originOf(4);
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await push(channelA, origin, [1, 2, 3], node: 'A');
    await channelA.close();
    final channelB = await connect('B');
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    await receiveVector(channelB);
    expect(await drainBatches(channelB), isNotEmpty);
    int savedCursor() => GroupLog(groupDir(), relay.config).cursorOf('B', origin);
    expect(savedCursor(), 0, reason: 'the ack is still only in memory');

    await relay.stop();

    expect(savedCursor(), 3, reason: 'the relay command exits as soon as stop returns');
    await channelB.close();
  });

  test('a batch with an envelope no manifest covers is refused and stores nothing', () async {
    await startRelay();
    final origin = originOf(3);
    final channel = await connect('A');
    await sendRegistryAndVector(channel);
    expect(await channel.receive(), isA<ChangeBatchMessage>(), reason: 'the end marker: nothing to serve');

    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 2)]
      },
      manifests: [manifestOver(origin, 0, 1)],
      envelopes: [envelope(origin, 1, 'A'), envelope(origin, 2, 'A')],
    ));

    await expectLater(channel.receive(), throwsA(isA<TransportClosedException>()));
    expect(GroupLog(groupDir(), relay.config).heldSeqs(origin), isEmpty);
    await channel.close();
  });

  test('a late joiner receives the history pushed before it first connected', () async {
    await startRelay();
    final origin = originOf(5);
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await push(channelA, origin, [1, 2, 3], node: 'A');
    await channelA.close();

    final (_, received) = await sync('late');
    expect(received.map((e) => e.originSeq), [1, 2, 3]);
  });

  test('after a full session the relay vector holds the client origin, so nothing is re-pushed', () async {
    await startRelay();
    final origin = originOf(6);
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await push(channelA, origin, [1, 2, 3], node: 'A');
    await channelA.close();
    await sync('B');

    final (vector, received) = await sync('A');
    expect(vector[origin], 3, reason: 'a client that sends only what lies above the relay vector sends nothing');
    expect(received, isEmpty, reason: 'A authored it all');
  });

  test('pushing the same seq twice stores it once and delivery still works', () async {
    await startRelay();
    final origin = originOf(7);
    await sync('B');
    for (var session = 0; session < 2; session++) {
      final channelA = await connect('A');
      await sendRegistryAndVector(channelA);
      await push(channelA, origin, [1, 2], node: 'A');
      await channelA.close();
    }
    final (_, received) = await sync('B');
    expect(received.map((e) => e.originSeq), [1, 2], reason: 'each envelope once, no batch error');
  });

  test('declared holes keep the relay top across compaction and a restart', () async {
    await startRelay();
    final origin = originOf(8);
    await sync('B');
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await push(channelA, origin, [1, 2, 4], node: 'A', to: 4);
    await channelA.close();
    final (_, received) = await sync('B');
    expect(received.map((e) => e.originSeq), [1, 2, 4]);

    var (vector, _) = await sync('A');
    expect(vector[origin], 4, reason: 'the hole at 3 was declared, so top moves past it');
    await relay.stop();
    await startRelay();
    (vector, _) = await sync('A');
    expect(vector[origin], 4, reason: 'compacted and restarted: the relay still knows the origin');
  });

  /// A relay-mode author: pushes everything above the relay vector up to
  /// [head] (every seq present), the way the PR-2 client will.
  Future<(Map<OriginId, int>, int)> authorSession(String member, OriginId origin, int head) async {
    final channel = await connect(member);
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    final relayVector = (await receiveVector(channel)).vector;
    await drain(channel);
    final from = relayVector[origin] ?? 0;
    final pushed = head - from;
    if (pushed > 0) {
      await push(channel, origin, [for (var s = from + 1; s <= head; s++) s], node: member);
    }
    await channel.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return (relayVector, pushed);
  }

  test('the relay tells a lagging member which ranges it lost and never skips them', () async {
    final size = envelope(originOf(9), 1, 'A').encode().length;
    // Room for two envelopes and the one manifest of the batch.
    await startRelay(
        config: RelayConfig(logBytesLimit: GroupLog.diskCost(size) * 3 + 10, minSecondsBetweenHandshakesPerSource: 0));
    final origin = originOf(9);
    await sync('slow');
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await push(channelA, origin, [1, 2, 3, 4, 5, 6], node: 'A');
    await channelA.close();

    final channel = await connect('slow');
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    final gap = await channel.receive() as RelayGap;
    expect(gap.lost[origin], [SeqRange(0, 4)]);
    final received = await drain(channel);
    expect(received.map((e) => e.originSeq), [5, 6]);
    await channel.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final log = GroupLog(groupDir(), relay.config);
    expect(log.cursorOf('slow', origin), 0, reason: 'the cursor must not jump over 1-4');
  });

  test('a member that closes the gap by LAN stops seeing it', () async {
    final size = envelope(originOf(9), 1, 'A').encode().length;
    await startRelay(
        config: RelayConfig(logBytesLimit: GroupLog.diskCost(size) * 2 + 10, minSecondsBetweenHandshakesPerSource: 0));
    final origin = originOf(9);
    await sync('slow');
    final channelA = await connect('A');
    await sendRegistryAndVector(channelA);
    await push(channelA, origin, [1, 2, 3, 4, 5, 6], node: 'A');
    await channelA.close();

    final channel = await connect('slow');
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {origin: 6}));
    await receiveVector(channel);
    expect(await drain(channel), isEmpty);
    await channel.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(GroupLog(groupDir(), relay.config).gapFor('slow'), isEmpty);
  });

  test('three sessions at a full cap with a lagging member: no repeated re-push, no ingest cap hit', () async {
    final size = envelope(originOf(10), 1, 'A').encode().length;
    await startRelay(
        config: RelayConfig(
      logBytesLimit: GroupLog.diskCost(size) * 3,
      maxIngestEnvelopesPerSession: 8,
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
    ));
    final origin = originOf(10);
    await sync('slow');
    var head = 8;
    final (_, firstPushed) = await authorSession('A', origin, head);
    expect(firstPushed, 8);

    final pushedPerSession = <int>[];
    final vectors = <int>[];
    for (var session = 0; session < 3; session++) {
      final (_, pulled) = await sync('slow');
      expect(pulled.map((e) => e.originSeq).toSet().length, pulled.length, reason: 'no seq twice');
      head++;
      final (vector, pushed) = await authorSession('A', origin, head);
      vectors.add(vector[origin]!);
      pushedPerSession.add(pushed);
    }
    expect(pushedPerSession, everyElement(lessThanOrEqualTo(1)), reason: 'only the one new envelope is pushed');
    expect(vectors.toSet().length, lessThanOrEqualTo(3));
    expect(vectors, everyElement(greaterThan(5)), reason: 'never lowered to the lagging cursor 0');
    expect(logLines.where((l) => l.contains('session-error')), isEmpty);
  });

  test('a lost range that has room again is re-pushed by the author and delivered to the lagging member', () async {
    final size = envelope(originOf(11), 1, 'A').encode().length;
    await startRelay(
        config: RelayConfig(logBytesLimit: GroupLog.diskCost(size) * 3, minSecondsBetweenHandshakesPerSource: 0));
    final origin = originOf(11);
    await sync('slow');
    await authorSession('A', origin, 4); // seq 1 is evicted for slow
    await sync('slow'); // pulls 2-4, still lacks 1
    await authorSession('A', origin, 4); // A consumes its own items, so nothing pins the log
    final log = GroupLog(groupDir(), relay.config)..compact();
    expect(log.hasLost(origin, 1, 1), isTrue);

    final (vector, pushed) = await authorSession('A', origin, 4);
    expect(vector[origin], 0, reason: 'there is room now, so the author is asked for seq 1 again');
    expect(pushed, 4);
    final (_, refill) = await sync('slow');
    expect(refill.map((e) => e.originSeq), contains(1));
  });

  // RELAY_MANIFEST_CAP=4096 runs this at the default caps: about 5 000 synced
  // writes, too slow for every run.
  test('an author at its manifest caps still syncs a new envelope end to end', () async {
    final cap = int.tryParse(Platform.environment['RELAY_MANIFEST_CAP'] ?? '') ?? 8;
    await startRelay(
        config: RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      maxAcceptsPerSourcePer10s: _loopbackAccepts,
      maxPendingPerSource: _loopbackPending,
      maxConnectionsPerSource: _loopbackSessions,
      maxManifestsPerOrigin: cap,
      maxIngestManifestsPerSession: cap,
    ));
    final origin = originOf(12);
    OriginManifest manifestOf(int from, int to) =>
        OriginManifest(origin: origin, fromSeq: from, toSeq: to, hashes: [Uint8List(32)], sig: Uint8List(64));
    // Each held seq carries its own manifest, as an author that signs every
    // session's few changes leaves them.
    ChangeBatchMessage heldSeqs(int batchId, List<int> seqs) => ChangeBatchMessage(
          batchId: batchId,
          ranges: {
            origin: [SeqRange(seqs.first - 1, seqs.last)]
          },
          envelopes: [for (final seq in seqs) envelope(origin, seq, 'A')],
          manifests: [for (final seq in seqs) manifestOf(seq - 1, seq)],
        );
    final nextSeq = ChangeBatchMessage(
      batchId: 99,
      ranges: {
        origin: [SeqRange(cap, cap + 1)]
      },
      envelopes: [envelope(origin, cap + 1, 'A')],
      manifests: [manifestOf(cap, cap + 1)],
    );
    Map<String, List<int>> logFiles() => {
          for (final file in groupDir().listSync(recursive: true).whereType<File>())
            if (file.path.contains('/log/') || file.path.endsWith('/index.json')) file.path: file.readAsBytesSync(),
        };
    await sync('slow'); // a member that stays away keeps every envelope held

    // The author reads only the end marker: a timed-out read left pending by
    // drain would swallow the next ack.
    Future<void> receiveEndMarker(SecureChannel channel) async =>
        expect(await channel.receive(), isA<ChangeBatchMessage>().having((b) => b.envelopes, 'envelopes', isEmpty));

    final first = await connect('A');
    await sendRegistryAndVector(first);
    await receiveEndMarker(first);
    // Small batches keep each store well under the idle frame timeout.
    const perBatch = 25;
    for (var batchStart = 1; batchStart <= cap; batchStart += perBatch) {
      await first.send(
          heldSeqs(batchStart, [for (var seq = batchStart; seq < min(batchStart + perBatch, cap + 1); seq++) seq]));
      expect(await first.receive(), isA<BatchAck>());
    }
    final before = logFiles();
    await first.send(nextSeq);
    await expectLater(first.receive(), throwsA(anything), reason: 'the new manifest past the cap ends the session');
    expect(logFiles(), before, reason: 'the refused batch changes no file');

    final second = await connect('A');
    await sendRegistryAndVector(second);
    await receiveEndMarker(second);
    await second.send(nextSeq);
    expect(await second.receive(), isA<BatchAck>());
    await second.close();

    final slow = await connect('slow');
    await sendRegistryAndVector(slow);
    final served = await drainBatches(slow);
    await slow.close();
    final newest = served.singleWhere((batch) => batch.envelopes.any((e) => e.originSeq == cap + 1));
    expect(newest.manifests.where((m) => m.origin == origin && m.coversSeq(cap + 1)), isNotEmpty,
        reason: 'receivers refuse an envelope that arrives without a manifest');
    expect(logLines, contains('session-error type=MalformedMessageException'));
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('dropping 40 clients mid-session leaves no sockets open', () async {
    if (!File(_procTcpTables.first).existsSync()) return markTestSkipped('needs /proc/net/tcp');
    await startRelay();
    final port = relay.boundPort!;

    for (var i = 0; i < 40; i++) {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.add(utf8.encode(upgradeRequestText));
      await socket.flush();
      socket.add(Uint8List.fromList([0x82, 0x81, 0, 0, 0, 0, 0x41]));
      await socket.flush();
      socket.destroy();
    }
    // On a loaded runner the relay can take more than a second to close all 40.
    final deadline = DateTime.now().add(_socketCloseTimeout);
    while (_openSocketsOnPort(port) > 1 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(_socketPollInterval);
    }

    expect(_openSocketsOnPort(port), 1, reason: 'only the listener');
  });

  test('a frame with a non-minimal length encoding is a protocol error', () async {
    await startRelay();
    final socket = await Socket.connect('127.0.0.1', relay.boundPort!);
    final received = <int>[];
    final closed = Completer<void>();
    socket.listen(received.addAll, onDone: closed.complete, onError: (_) => closed.complete());
    socket.add(utf8.encode(upgradeRequestText));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Binary, masked, 16-bit length marker (126) carrying the length 5.
    socket.add([0x82, 0xFE, 0x00, 0x05, 0, 0, 0, 0, 1, 2, 3, 4, 5]);
    await closed.future.timeout(const Duration(seconds: 3));
    socket.destroy();
    // A close frame with status 1002 (protocol error), not 1000.
    final closeFrame = [0x88, 0x02, 0x03, 0xEA];
    expect(
      List.generate(received.length - 3, (i) => received.sublist(i, i + 4).toString()),
      contains(closeFrame.toString()),
    );
  });

  test('a range that starts above the relay top does not pre-claim the seqs below it', () async {
    await startRelay();
    final origin = originOf(12);
    await sync('B');
    final attacker = await connect('A');
    await sendRegistryAndVector(attacker);
    await attacker.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(500, 600)]
      },
      manifests: [manifestOver(origin, 599, 600)],
      envelopes: [envelope(origin, 600, 'A')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await attacker.close();

    final real = await connect('C');
    await sendRegistryAndVector(real);
    await push(real, origin, [550], node: 'C');
    await real.close();
    final log = GroupLog(groupDir(), relay.config);
    expect(log.heldSeqs(origin), containsAll([550, 600]), reason: 'the real seq 550 is accepted');
    expect(log.topOf(origin), 550, reason: 'only the real range counts; 600 stays above the hole');
  });

  test('a completed session writes meta.json and refreshes the member last-seen every time', () async {
    await startRelay();
    await sync('A');
    final meta = File('${groupDir().path}/meta.json');
    expect(meta.readAsStringSync(), contains('last_completed_session'));
    final members = File('${groupDir().path}/members.json');
    final first = members.readAsStringSync();

    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sync('A');
    expect(members.readAsStringSync(), isNot(first), reason: 'last_seen moves on every session, not only at pin time');
  });

  test('a group whose directory turns read-only is logged by the sweep, and the other groups are still swept',
      () async {
    const otherToken = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
    await startRelay(config: _dormantAtOnce, tokens: {tokenHex, otherToken});
    await sync('A');
    final stuck = groupDir();
    await (await connect('B', token: hex(otherToken))).close();
    final other = stuck.parent.listSync().whereType<Directory>().singleWhere((dir) => dir.path != stuck.path);
    await Future<void>.delayed(const Duration(milliseconds: 100)); // both groups are now due to be marked dormant

    Process.runSync('chmod', ['555', stuck.path]);
    try {
      relay.sweepNow();
    } finally {
      Process.runSync('chmod', ['700', stuck.path]);
    }

    expect(logLines, contains('sweep-error type=PathAccessException'));
    expect(File('${other.path}/meta.json').readAsStringSync(), contains('"dormant_noted":true'));
  }, skip: _runsAsRoot ? 'root writes into a read-only directory' : false);

  test('a relay whose first sweep fails for one group still binds and serves', () async {
    final stuck = GroupLog(Directory('${tempDir.path}/state/stuck'), const RelayConfig())
      ..backdateLastSessionForTest(const Duration(days: 35));
    // Opening a group makes its directory writable again (chmod 700), so a
    // directory where the sweep writes meta.json's temporary file blocks the write.
    Directory('${stuck.directory.path}/meta.json.tmp').createSync();

    await startRelay();
    final (vector, _) = await sync('A');

    expect(vector, isEmpty);
    expect(logLines, contains('sweep-error type=FileSystemException'));
  });

  test('a sweep marks an idle group dormant at 30 days', () async {
    await startRelay();
    await sync('A');
    final log = GroupLog(groupDir(), relay.config);
    log.backdateLastSessionForTest(const Duration(days: 35));
    expect(log.isDormant, isTrue);
    log.sweep();
    expect(log.isDormantNoted, isTrue);
  });

  group('handshake pacing behind a reverse proxy', () {
    const pacedConfig = RelayConfig(minSecondsBetweenHandshakesPerSource: 60);
    final openSockets = <WebSocket>[];

    tearDown(() async {
      for (final socket in openSockets) {
        await socket.close();
      }
      openSockets.clear();
    });

    Future<void> upgrade(String forwardedFor) async {
      final socket = await WebSocket.connect(
        'ws://127.0.0.1:${relay.boundPort}/sync',
        headers: {'X-Forwarded-For': forwardedFor},
      );
      openSockets.add(socket);
    }

    Matcher refusedForPacing() => throwsA(isA<WebSocketException>());

    test('a forwarded address from an untrusted peer is ignored', () async {
      await startRelay(config: pacedConfig);
      await upgrade('198.51.100.1');

      await expectLater(upgrade('198.51.100.2'), refusedForPacing(), reason: 'both count as 127.0.0.1');
      expect(logLines, contains('refused reason=handshake-pacing'));
    });

    test('a trusted proxy keeps clients apart by their forwarded address', () async {
      await startRelay(
        config: RelayConfig(
          minSecondsBetweenHandshakesPerSource: 60,
          trustedProxies: ProxyRange.parseList('127.0.0.1'),
        ),
      );
      await upgrade('198.51.100.1');
      await upgrade('198.51.100.2');

      await expectLater(upgrade('198.51.100.1'), refusedForPacing(), reason: 'the same client again');
      await expectLater(
        upgrade('192.0.2.66, 198.51.100.2'),
        refusedForPacing(),
        reason: 'a hop the client wrote itself does not make a new client',
      );
    });
  });

  test('IPv6 sources are keyed by their /48 for pending limits and by their /56 for sessions', () {
    expect(sourceKeyOf('2001:db8:1:2::1', 48), sourceKeyOf('2001:db8:1:ff00::1', 48));
    expect(sourceKeyOf('2001:db8:2::1', 48), isNot(sourceKeyOf('2001:db8:1::1', 48)));
    expect(sourceKeyOf('2001:db8:1:200::1', 56), sourceKeyOf('2001:db8:1:2ff::1', 56));
    expect(sourceKeyOf('2001:db8:1:200::1', 56), isNot(sourceKeyOf('2001:db8:1:300::1', 56)));
    expect(sourceKeyOf('127.0.0.1', 48), '127.0.0.1');
  });

  test('IPv4-mapped IPv6 sources are keyed as the plain IPv4 address', () {
    expect(sourceKeyOf('::ffff:192.168.1.10', 48), '192.168.1.10');
    expect(sourceKeyOf('::ffff:192.168.1.10', 56), sourceKeyOf('192.168.1.10', 56));
    expect(sourceKeyOf('::ffff:192.168.1.10', 48), isNot(sourceKeyOf('::ffff:192.168.1.11', 48)));
    expect(sourceKeyOf('::1', 48), startsWith('ipv6:'));
  });
}
