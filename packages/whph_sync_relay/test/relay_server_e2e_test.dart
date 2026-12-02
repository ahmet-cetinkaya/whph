import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support_client.dart';

/// Runs the real `RelayServer` over real WebSockets: the path the unit tests
/// bypass. Every client is a PR-2-style initiator: Noise `XX`, relay static
/// pinned, token appended to `Hello`.
void main() {
  late Directory tempDir;
  late RelayServer relay;
  late List<String> logLines;
  // A device keeps one Noise static key for good; the relay pins it per member.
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

  /// Connects as [memberId] and returns the secure channel after `HelloAck`.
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

  Future<void> sendRegistryAndVector(SecureChannel channel) async {
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    expect(await channel.receive(), isA<VectorExchange>());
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

  test('A pushes, B receives, A does not get its own data back (through _serveSocket)', () async {
    await startRelay();
    // B joins the group first (its mailbox is how the relay knows the members).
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
    expect(await channelB.receive(), isA<VectorExchange>());
    final batch = await channelB.receive() as ChangeBatchMessage;
    expect(batch.envelopes.single.originSeq, 1);
    expect(batch.envelopes.single.node, 'A');
    await channelB.send(BatchAck(batch.batchId));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await channelB.close();

    // A reconnects: nothing of its own comes back.
    final channelA2 = await connect('A');
    await channelA2.send(OriginRegistry(const []));
    await channelA2.send(VectorExchange(vector: {}));
    final vector = await channelA2.receive() as VectorExchange;
    expect(vector.vector, isEmpty);
    await expectLater(channelA2.receive().timeout(const Duration(milliseconds: 300)), throwsA(isA<TimeoutException>()));
    await channelA2.close();
  });

  test('a wrong token is refused before any sync traffic', () async {
    await startRelay();
    await expectLater(connect('A', token: Uint8List(32)), throwsA(anything));
    expect(logLines, contains('refused reason=auth-failed'));
  });

  test('a second static claiming a pinned member id is refused, also after a restart (M1)', () async {
    await startRelay();
    final first = await connect('A');
    await first.close();
    await relay.stop();
    await startRelay();
    memberKeys.clear(); // a different device now claims member id A
    await expectLater(connect('A'), throwsA(anything), reason: 'a different static must not take over A');
    expect(logLines, contains('refused reason=pin-mismatch'));
  });

  test('probe P3: refused requests do not release connection slots (H1)', () async {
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
      reason: 'the one slot is still taken by the first connection',
    );
    await first.close();
  });

  test('probe P4: an oversized frame before the handshake closes the connection (H2)', () async {
    await startRelay();
    final socket = await WebSocket.connect('ws://127.0.0.1:${relay.boundPort}/sync');
    final closed = Completer<void>();
    socket.listen((_) {}, onDone: closed.complete, onError: (_) => closed.complete());
    socket.add(Uint8List(maxRelayMessageBytes + 1));
    await closed.future.timeout(const Duration(seconds: 3));
  });

  test('a session is closed at its total deadline even while active (M5)', () async {
    await startRelay(
        config: const RelayConfig(
      minSecondsBetweenHandshakesPerSource: 0,
      sessionDeadline: Duration(milliseconds: 600),
    ));
    final channel = await connect('A');
    await expectLater(channel.receive(), throwsA(isA<TransportClosedException>()));
  });

  test('state directory is owner-only (M6) and group names do not leak the token (L1)', () async {
    await startRelay();
    final channel = await connect('A');
    await channel.close();
    if (!Platform.isWindows) {
      expect(Directory('${tempDir.path}/state').statSync().mode & 0x1FF, 0x1C0); // 0700
      expect(groupDir().statSync().mode & 0x1FF, 0x1C0);
    }
    expect(groupDir().path, isNot(contains(tokenHex.substring(0, 12))));
  });
}
