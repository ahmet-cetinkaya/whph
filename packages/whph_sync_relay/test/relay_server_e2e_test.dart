import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support_client.dart';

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

  Future<void> startRelay({RelayConfig config = const RelayConfig(minSecondsBetweenHandshakesPerSource: 0)}) async {
    relay = RelayServer(
      credentials: RelayCredentials(staticKeyHex: toHex(relayKeyBytes), tokens: {tokenHex}),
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

  Future<SecureChannel> connect(String memberId, {Uint8List? token, X25519KeyPair? key}) async {
    final relayKey = await X25519KeyPair.fromPrivateKey(relayKeyBytes);
    final transport = await ClientWebSocketTransport.connect(relay.boundPort!);
    final hello = SyncCodec.encode(Hello.current(appVersion: 't', memberId: memberId, deviceName: 'd', wallMs: 0));
    final (channel, _) = await SecureChannel.handshake(
      transport: transport,
      initiator: true,
      staticKey: key ?? (memberKeys[memberId] ??= await X25519KeyPair.generate()),
      acceptRemoteStatic: (pub) => constantTimeEquals(pub, relayKey.publicKey),
      hello: Uint8List.fromList([...hello, ...(token ?? hex(tokenHex))]),
    );
    expect(await channel.receive(), isA<HelloAck>());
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

  test('a refused request does not release a connection slot', () async {
    await startRelay(
        config: const RelayConfig(
      maxConcurrentConnections: 1,
      maxConnectionsPerSource: 1,
      minSecondsBetweenHandshakesPerSource: 0,
    ));
    final first = await WebSocket.connect('ws://127.0.0.1:${relay.boundPort}/sync');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final http = HttpClient();
    for (var i = 0; i < 5; i++) {
      final request = await http.getUrl(Uri.parse('http://127.0.0.1:${relay.boundPort}/health'));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 200);
    }
    http.close();
    await expectLater(
      WebSocket.connect('ws://127.0.0.1:${relay.boundPort}/sync'),
      throwsA(isA<WebSocketException>()),
      reason: 'one slot still taken',
    );
    await first.close();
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
      envelopes: [for (final seq in seqs) envelope(origin, seq, node)],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  /// Receives and acks batches until the relay is quiet; returns what it sent.
  Future<List<ChangeEnvelope>> drain(SecureChannel channel) async {
    final received = <ChangeEnvelope>[];
    try {
      while (true) {
        final message = await channel.receive().timeout(const Duration(milliseconds: 400));
        if (message is! ChangeBatchMessage) continue;
        received.addAll(message.envelopes);
        await channel.send(BatchAck(message.batchId));
      }
    } on TimeoutException {
      return received;
    }
  }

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

  const upgradeRequest = 'GET /sync HTTP/1.1\r\n'
      'Host: 127.0.0.1\r\n'
      'Upgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
      'Sec-WebSocket-Version: 13\r\n\r\n';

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
    await startRelay(config: RelayConfig(logBytesLimit: size * 2 + 10, minSecondsBetweenHandshakesPerSource: 0));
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
    await startRelay(config: RelayConfig(logBytesLimit: size * 2 + 10, minSecondsBetweenHandshakesPerSource: 0));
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
      logBytesLimit: size * 3,
      maxIngestEnvelopesPerSession: 8,
      minSecondsBetweenHandshakesPerSource: 0,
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
    await startRelay(config: RelayConfig(logBytesLimit: size * 3, minSecondsBetweenHandshakesPerSource: 0));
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

  test('dropping 40 clients mid-session leaves no sockets open', () async {
    if (!File(_procTcpTables.first).existsSync()) return markTestSkipped('needs /proc/net/tcp');
    await startRelay();
    final port = relay.boundPort!;

    for (var i = 0; i < 40; i++) {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.add(utf8.encode(upgradeRequest));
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
    socket.add(utf8.encode(upgradeRequest));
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

  test('IPv6 sources are paced by their /64 prefix', () {
    expect(pacingKeyOf('2001:db8:1:2:3:4:5:6'), pacingKeyOf('2001:db8:1:2:ff:ff:ff:ff'));
    expect(pacingKeyOf('2001:db8:3:4:3:4:5:6'), isNot(pacingKeyOf('2001:db8:1:2:3:4:5:6')));
    expect(pacingKeyOf('127.0.0.1'), '127.0.0.1');
  });

  test('IPv4-mapped IPv6 sources are paced as the plain IPv4 address', () {
    expect(pacingKeyOf('::ffff:192.168.1.10'), '192.168.1.10');
    expect(pacingKeyOf('::ffff:192.168.1.10'), pacingKeyOf('192.168.1.10'));
    expect(pacingKeyOf('::ffff:192.168.1.10'), isNot(pacingKeyOf('::ffff:192.168.1.11')));
    expect(pacingKeyOf('::1'), startsWith('ipv6:'));
  });
}
