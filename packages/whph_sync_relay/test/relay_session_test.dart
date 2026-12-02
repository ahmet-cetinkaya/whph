import 'dart:io';
import 'dart:typed_data';
import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

/// End-to-end relay-session tests over in-memory transports: the exact flow
/// PR-2's client will drive (token beside `Hello`, registry, vector, batch,
/// ack) exercised against the real `SecureChannel` handshake.
void main() {
  late Directory tempDir;
  const tokenHex = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('whph-relay-session-');
  });
  tearDown(() async {
    await tempDir.delete(recursive: true);
  });
  Uint8List tokenBytes() => Uint8List.fromList(
      [for (var i = 0; i < tokenHex.length; i += 2) int.parse(tokenHex.substring(i, i + 2), radix: 16)]);

  Uint8List hexToBytes(String hex) =>
      Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

  /// Drives one client connection against a fresh [RelaySession] the way
  /// `RelayServer._serveSocket` does, minus HTTP: handshake, token check
  /// from the trailing bytes, pinning, then the session loop.
  Future<(SecureChannel, RelaySession, Future<void>)> connectClient({
    required RelayCredentials credentials,
    required MailboxStore store,
    required String memberId,
    X25519KeyPair? clientKey,
  }) async {
    final (clientEnd, relayEnd) = InMemoryTransport.pair();
    final relayKey = await X25519KeyPair.fromPrivateKey(hexToBytes(credentials.staticKeyHex));
    final clientStatic = clientKey ?? await X25519KeyPair.generate();

    final relaySide = () async {
      var (channel, helloBytes) = await SecureChannel.handshake(
        transport: relayEnd,
        initiator: false,
        staticKey: relayKey,
        acceptRemoteStatic: (_) => true,
      );
      return (channel, helloBytes!);
    }();

    final hello = Hello.current(appVersion: 'test', memberId: memberId, deviceName: 'd', wallMs: 0);
    var helloFrame = SyncCodec.encode(hello);
    helloFrame = Uint8List.fromList([...helloFrame, ...tokenBytes()]);
    final clientHandshake = await SecureChannel.handshake(
      transport: clientEnd,
      initiator: true,
      staticKey: clientStatic,
      // The client pins the relay's static (FR-121).
      acceptRemoteStatic: (pub) => constantTimeEquals(pub, relayKey.publicKey),
      hello: helloFrame,
    );

    final (relayChannel, helloBytes) = await relaySide;
    // Token check (PR-2 client contract): token is trailing 32 bytes of Hello.
    if (helloBytes.length < 32) {
      await clientHandshake.$1.close();
      throw Exception('Hello too short');
    }
    final presented = helloBytes.sublist(helloBytes.length - 32);
    expect(credentials.acceptsToken(presented), isTrue,
        reason: 'Hello payload carries the 32-byte token (PR-2 client contract)');
    final decoded = SyncCodec.decode(helloBytes.sublist(0, helloBytes.length - 32));
    expect(decoded, isA<Hello>());
    final session = RelaySession(channel: relayChannel, store: store, memberId: (decoded as Hello).memberId);
    // Run the session loop in the background; the test drives the client.
    final sessionRun = session.run(decoded);
    // Let the session send its HelloAck first.
    await Future<void>.delayed(Duration.zero);
    return (clientHandshake.$1, session, sessionRun);
  }

  ChangeEnvelope envelopeFor(OriginId origin, int seq, String node) => ChangeEnvelope(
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

  test('member A pushes its own change, B pulls it, A never gets it back (FR-104/FR-106)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = MailboxStore(Directory('${tempDir.path}/g'), const RelayConfig());
    // The group's members are the mailboxes that exist; B joined earlier.
    store.mailboxFor('B');

    final (channelA, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 2)));
    expect(await channelA.receive(), isA<HelloAck>());
    await channelA.send(OriginRegistry(const []));
    await channelA.send(VectorExchange(vector: {}));
    expect(await channelA.receive(), isA<VectorExchange>());
    // A authored the change, so its node is A itself.
    await channelA.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      manifests: [_manifest(origin, 0, 1)],
      envelopes: [envelopeFor(origin, 1, 'A')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(store.load('B').map((e) => e.fromSeq), [1]);
    expect(store.load('A'), isEmpty, reason: 'the pusher never gets its own data back');

    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    expect(await channelB.receive(), isA<VectorExchange>());
    final batch = await channelB.receive() as ChangeBatchMessage;
    expect(batch.envelopes.map((e) => e.originSeq), [1]);
    expect(batch.ranges[origin], [SeqRange(0, 1)], reason: 'exact single-seq range, nothing beyond the held seq');
    expect(batch.manifests, hasLength(1), reason: 'the author-signed manifest travels with the envelope (FR-105)');
    await channelB.send(BatchAck(0));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(store.load('B'), isEmpty, reason: 'acked: deleted (FR-106)');
    expect(store.loadManifests('B'), isEmpty);
  });

  test('a change relayed for another author reaches everyone but pusher and author', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = MailboxStore(Directory('${tempDir.path}/g'), const RelayConfig());
    for (final member in ['A', 'B', 'C']) {
      store.mailboxFor(member);
    }
    final (channelA, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 4)));
    expect(await channelA.receive(), isA<HelloAck>());
    await channelA.send(OriginRegistry(const []));
    await channelA.send(VectorExchange(vector: {}));
    expect(await channelA.receive(), isA<VectorExchange>());
    await channelA.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      envelopes: [envelopeFor(origin, 1, 'C')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(store.load('B').map((e) => e.fromSeq), [1]);
    expect(store.load('C'), isEmpty, reason: 'the author already has it');
    expect(store.load('A'), isEmpty, reason: 'the pusher already has it');
  });

  test('a mailbox bigger than one frame is served in batches that each fit (M2)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = MailboxStore(Directory('${tempDir.path}/g'), const RelayConfig());
    final origin = OriginId(Uint8List.fromList(List.filled(16, 6)));
    for (var seq = 1; seq <= 5; seq++) {
      final big = ChangeEnvelope(
        tbl: 'note',
        pk: 'row-$seq',
        col: 'body',
        hlc: Hlc.pack(1000, 1),
        node: 'A',
        origin: origin,
        originSeq: seq,
        epoch: EpochId(1, 'creator'),
        nonce: List.filled(24, 1),
        ciphertext: List.filled(SyncLimits.maxValueBytes, 9),
      );
      store.store('B', origin, seq, seq, big.encode());
    }
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    expect(await channelB.receive(), isA<VectorExchange>());
    var received = 0;
    var batches = 0;
    while (received < 5) {
      final batch = await channelB.receive() as ChangeBatchMessage;
      received += batch.envelopes.length;
      batches++;
      await channelB.send(BatchAck(batch.batchId));
    }
    expect(batches, greaterThan(1));
  });

  test('a truncated stored frame is skipped and deleted, not served forever (M3)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = MailboxStore(Directory('${tempDir.path}/g'), const RelayConfig());
    final origin = OriginId(Uint8List.fromList(List.filled(16, 8)));
    store.store('B', origin, 1, 1, Uint8List.fromList([1, 2, 3])); // a crash-truncated frame
    store.store('B', origin, 2, 2, envelopeFor(origin, 2, 'A').encode());
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    expect(await channelB.receive(), isA<VectorExchange>());
    final batch = await channelB.receive() as ChangeBatchMessage;
    expect(batch.envelopes.map((e) => e.originSeq), [2]);
    expect(store.load('B').map((e) => e.fromSeq), [2], reason: 'the broken frame is gone');
  });

  test('KeyHandover on the relay leg is refused (FR-104a)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = MailboxStore(Directory('${tempDir.path}/g'), const RelayConfig());
    final (channel, session, sessionRun) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final answer = await channel.receive();
    expect(answer, isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    final served = await channel.receive();
    expect(served, isA<VectorExchange>());
    // Attach the error listener before sending KeyHandover so the async
    // error from session.run() is not unhandled.
    final errorExpect = expectLater(sessionRun, throwsA(isA<MalformedMessageException>()));
    // The session loop must reject key material by closing.
    await channel.send(KeyHandover([
      EpochKeyGrant(epoch: EpochId(2, 'creator'), key: List.filled(32, 5)),
    ]));
    await errorExpect;
    expect(session, isNotNull);
  });

  test('token check happens before any sync traffic (FR-103)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final (clientEnd, relayEnd) = InMemoryTransport.pair();
    final relayKey = await X25519KeyPair.fromPrivateKey(hexToBytes(credentials.staticKeyHex));

    final hello = Hello.current(appVersion: 'test', memberId: 'A', deviceName: 'd', wallMs: 0);
    var helloFrame = SyncCodec.encode(hello);
    final wrongToken = Uint8List.fromList(List.filled(32, 0xAB));
    helloFrame = Uint8List.fromList([...helloFrame, ...wrongToken]);

    final relaySide = SecureChannel.handshake(
      transport: relayEnd,
      initiator: false,
      staticKey: relayKey,
      acceptRemoteStatic: (_) => true,
    );
    final clientHandshake = await SecureChannel.handshake(
      transport: clientEnd,
      initiator: true,
      staticKey: await X25519KeyPair.generate(),
      acceptRemoteStatic: (pub) => constantTimeEquals(pub, relayKey.publicKey),
      hello: helloFrame,
    );
    final (_, helloBytes) = await relaySide;
    final presented = helloBytes!.sublist(helloBytes.length - 32);
    expect(credentials.acceptsToken(presented), isFalse,
        reason: 'an unknown token must be rejected before the session starts');
    await clientHandshake.$1.close();
  });
}

Future<Uint8List> _staticKey() async =>
    (await X25519KeyPair.fromPrivateKey(Uint8List.fromList(List.filled(32, 3)))).exportPrivateKey();

String bytesToHex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

OriginManifest _manifest(OriginId origin, int from, int to) => OriginManifest(
      origin: origin,
      fromSeq: from,
      toSeq: to,
      hashes: [Uint8List(32)],
      sig: Uint8List(64),
    );
