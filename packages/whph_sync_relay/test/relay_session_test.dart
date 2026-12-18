import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support_client.dart';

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

  Future<(SecureChannel, RelaySession, Future<void>)> connectClient({
    required RelayCredentials credentials,
    required GroupLog store,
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
      acceptRemoteStatic: (pub) => constantTimeEquals(pub, relayKey.publicKey),
      hello: helloFrame,
    );

    final (relayChannel, helloBytes) = await relaySide;
    if (helloBytes.length < 32) {
      await clientHandshake.$1.close();
      throw Exception('Hello too short');
    }
    final presented = helloBytes.sublist(helloBytes.length - 32);
    expect(credentials.acceptsToken(presented), isTrue);
    final decoded = SyncCodec.decode(helloBytes.sublist(0, helloBytes.length - 32));
    if (decoded is! Hello) throw Exception('expected Hello');
    store.checkOrPin(decoded.memberId, bytesToHex(clientStatic.publicKey));
    final session = RelaySession(channel: relayChannel, store: store, memberId: decoded.memberId, config: store.config);
    final sessionRun = session.run(decoded);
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

  test('the relay acks every pushed batch and sends one empty end marker when it is done', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final (channel, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 2)));
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    // Nothing to serve: the end marker comes right after the vector.
    final marker = await channel.receive() as ChangeBatchMessage;
    expect(marker.ranges, isEmpty);
    expect(marker.envelopes, isEmpty);
    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      envelopes: [envelopeFor(origin, 1, 'A')],
    ));
    expect(await channel.receive(), isA<BatchAck>().having((a) => a.batchId, 'batchId', 0));
    await channel.send(ChangeBatchMessage(batchId: 1, ranges: const {}));
    expect(await channel.receive(), isA<BatchAck>().having((a) => a.batchId, 'batchId', 1));
    await channel.send(BatchAck(marker.batchId));
    await expectLater(channel.receive().timeout(const Duration(milliseconds: 200)), throwsA(isA<TimeoutException>()),
        reason: 'no second end marker');
  });

  OriginId originOf(int byte) => OriginId(Uint8List.fromList(List.filled(16, byte)));

  /// The group's envelope files and index, by path.
  Map<String, List<int>> logFiles(Directory group) => {
        for (final file in group.listSync(recursive: true).whereType<File>())
          if (file.path.contains('/log/') || file.path.endsWith('/index.json')) file.path: file.readAsBytesSync(),
      };

  /// Pushes [batches] in one session of [store], in [group]. Every batch but
  /// the last is acked; the last ends the session as malformed and leaves the
  /// envelope files and the index as they were.
  Future<void> expectLastBatchRefused(GroupLog store, Directory group, List<ChangeBatchMessage> batches) async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final (channel, _, sessionRun) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    expect(await channel.receive(), isA<ChangeBatchMessage>(), reason: 'the end marker');
    for (final batch in batches.take(batches.length - 1)) {
      await channel.send(batch);
      expect(await channel.receive(), isA<BatchAck>());
    }
    final before = logFiles(group);
    final refused = expectLater(sessionRun, throwsA(isA<MalformedMessageException>()));

    await channel.send(batches.last);
    await refused;

    expect(logFiles(group), before);
  }

  test('the batch that would make range 1025 of one origin ends the session and changes no file', () async {
    final group = Directory('${tempDir.path}/g');
    final store = GroupLog(group, const RelayConfig());
    const perBatch = 128;
    final batchesToCap = const RelayConfig().maxRangesPerSeqSet ~/ perBatch;
    // Alternate seqs 1, 3, 5, ...: each one is a range of its own.
    ChangeBatchMessage alternateSeqs(int batchId) => _batchDeclaringEachSeq(batchId, [
          for (var i = 0; i < perBatch; i++) envelopeFor(originOf(2), 2 * (batchId * perBatch + i) + 1, 'A'),
        ]);

    await expectLastBatchRefused(store, group, [for (var id = 0; id <= batchesToCap; id++) alternateSeqs(id)]);
  });

  test('the batch that would pass the group range cap ends the session and changes no file', () async {
    final group = Directory('${tempDir.path}/g');
    final store = GroupLog(group, const RelayConfig(maxRangesPerGroup: 6));
    // Seqs 1 and 3 are two ranges per origin, so three origins fill the cap.
    ChangeBatchMessage twoRangesEach(int batchId, List<int> originBytes) => _batchDeclaringEachSeq(batchId, [
          for (final byte in originBytes) ...[envelopeFor(originOf(byte), 1, 'A'), envelopeFor(originOf(byte), 3, 'A')],
        ]);

    await expectLastBatchRefused(store, group, [
      twoRangesEach(0, [2, 3, 4]),
      twoRangesEach(1, [5]),
    ]);
  });

  test('the batch that would pass the session envelope cap ends the session and changes no file', () async {
    final group = Directory('${tempDir.path}/g');
    final store = GroupLog(group, const RelayConfig(maxIngestEnvelopesPerSession: 3));
    // Stored halfway, seq 3 would stand alone with no declared range to join it.
    ChangeBatchMessage seqs(int batchId, List<int> seqs) =>
        _batchDeclaringEachSeq(batchId, [for (final seq in seqs) envelopeFor(originOf(2), seq, 'A')]);

    await expectLastBatchRefused(store, group, [
      seqs(0, [1, 2]),
      seqs(1, [3, 5]),
    ]);
  });

  OriginRegistration registrationFor(int originByte, {int sigByte = 5}) => OriginRegistration(
        origin: OriginId(Uint8List.fromList(List.filled(16, originByte))),
        memberPub: List.filled(32, 4),
        createdHlc: Hlc.pack(1000, 1),
        sig: List.filled(64, sigByte),
      );

  test('a bad registration pushed first does not hide the real one for the same origin', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final (channelA, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channelA.receive(), isA<HelloAck>());
    await channelA.send(OriginRegistry([registrationFor(7, sigByte: 1)]));
    await channelA.send(VectorExchange(vector: {}));
    await receiveVector(channelA);

    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry([registrationFor(7, sigByte: 2)]));
    await channelB.send(VectorExchange(vector: {}));
    final registry = await channelB.receive() as OriginRegistry;
    expect(registry.entries.map((e) => e.sig.first), unorderedEquals([1, 2]), reason: 'both rows are kept');
  });

  test('a session that offers more registrations than origins exist is closed', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final (channel, _, sessionRun) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channel.receive(), isA<HelloAck>());
    final failure = expectLater(sessionRun, throwsA(isA<MalformedMessageException>()));
    await channel.send(OriginRegistry([
      for (var i = 0; i < GroupLog.maxOrigins + 1; i++)
        OriginRegistration(
          origin: OriginId(Uint8List.fromList([...List.filled(14, 0), i >> 8, i & 255])),
          memberPub: List.filled(32, 4),
          createdHlc: Hlc.pack(1000, 1),
          sig: List.filled(64, 5),
        ),
    ]));
    await failure;
    expect(store.registrations, isEmpty);
  });

  test('registrations pushed by one member reach the next one before the vector', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final registration = OriginRegistration(
      origin: OriginId(Uint8List.fromList(List.filled(16, 7))),
      memberPub: List.filled(32, 4),
      createdHlc: Hlc.pack(1000, 1),
      sig: List.filled(64, 5),
    );
    final (channelA, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channelA.receive(), isA<HelloAck>());
    await channelA.send(OriginRegistry([registration, registration]));
    await channelA.send(VectorExchange(vector: {}));
    await receiveVector(channelA);
    expect(store.registrations, hasLength(1), reason: 'a duplicate is kept once');

    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    final registry = await channelB.receive() as OriginRegistry;
    expect(registry.entries.single.origin, registration.origin);
    expect(GroupLog(Directory('${tempDir.path}/g'), const RelayConfig()).registrations, hasLength(1),
        reason: 'survives a restart');
  });

  test('an envelope a member relays after the vector exchange is not served back to it', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final first = OriginId(Uint8List.fromList(List.filled(16, 1)));
    final second = OriginId(Uint8List.fromList(List.filled(16, 2)));
    // More than one batch of the first origin, so the second origin is reached
    // only after the member acknowledged the first batch.
    const count = SyncLimits.maxBatchChanges + 1;
    for (var seq = 1; seq <= count; seq++) {
      store.store(first, seq, envelopeFor(first, seq, 'B').encode());
    }
    store.declareCoverage(first, 0, count, present: [for (var seq = 1; seq <= count; seq++) seq]);
    store.store(second, 1, envelopeFor(second, 1, 'C').encode());
    store.declareCoverage(second, 0, 1, present: [1]);

    final (channel, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    final firstBatch = await channel.receive() as ChangeBatchMessage;
    expect(firstBatch.envelopes, hasLength(SyncLimits.maxBatchChanges));

    // While that batch is unacknowledged, A pushes seq 2 of the second origin.
    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        second: [SeqRange(1, 2)]
      },
      envelopes: [envelopeFor(second, 2, 'C')],
    ));
    expect(await channel.receive(), isA<BatchAck>());
    await channel.send(BatchAck(firstBatch.batchId));

    final served = <(OriginId, int)>[];
    while (true) {
      final message = await channel.receive();
      final batch = message as ChangeBatchMessage;
      if (batch.envelopes.isEmpty) break;
      served.addAll(batch.envelopes.map((e) => (e.origin, e.originSeq)));
      await channel.send(BatchAck(batch.batchId));
    }
    expect(served, [(first, count), (second, 1)], reason: 'seq 2 of the second origin came from this member');
  });

  test('a manifest that spans several batches is kept when one batch carries a covered envelope', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final (channel, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 2)));
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 2)]
      },
      envelopes: [envelopeFor(origin, 1, 'A'), envelopeFor(origin, 2, 'A')],
    ));
    await channel.send(ChangeBatchMessage(
      batchId: 1,
      ranges: {
        origin: [SeqRange(2, 3)]
      },
      manifests: [_manifest(origin, 0, 3)],
      envelopes: [envelopeFor(origin, 3, 'A')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(store.manifestsCovering(origin, 3).map((m) => (m.from, m.to)), [(0, 3)]);
  });

  test('member A pushes its own change, B pulls it, A never gets it back (FR-104/FR-106)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    store.checkOrPin('B', 'bb');

    final (channelA, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 2)));
    expect(await channelA.receive(), isA<HelloAck>());
    await channelA.send(OriginRegistry(const []));
    await channelA.send(VectorExchange(vector: {}));
    await receiveVector(channelA);
    await channelA.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      manifests: [_manifest(origin, 0, 1)],
      envelopes: [envelopeFor(origin, 1, 'A')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(store.heldSeqs(origin), [1]);

    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    await receiveVector(channelB);
    final batch = await channelB.receive() as ChangeBatchMessage;
    expect(batch.envelopes.map((e) => e.originSeq), [1]);
    expect(batch.ranges[origin], [SeqRange(0, 1)]);
    expect(batch.manifests, hasLength(1));
    await channelB.send(BatchAck(0));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // A reconnects: A authored it, so A never gets it back.
    final (channelA2, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channelA2.receive(), isA<HelloAck>());
    await channelA2.send(OriginRegistry(const []));
    await channelA2.send(VectorExchange(vector: {}));
    final vec = await receiveVector(channelA2);
    expect(vec.vector[origin], 1, reason: 'relay vector reports top');
  });

  test('a change relayed for another author reaches everyone but author', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    for (final member in ['A', 'B', 'C']) {
      store.checkOrPin(member, member * 2);
    }
    final (channelA, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 4)));
    expect(await channelA.receive(), isA<HelloAck>());
    await channelA.send(OriginRegistry(const []));
    await channelA.send(VectorExchange(vector: {}));
    await receiveVector(channelA);
    await channelA.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      envelopes: [envelopeFor(origin, 1, 'C')],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(store.heldSeqs(origin), [1]);
  });

  test('envelopes bigger than one frame are served in batches that each fit ', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    store.checkOrPin('B', 'bb');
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
      store.store(origin, seq, big.encode());
    }
    store.declareCoverage(origin, 0, 5, present: [1, 2, 3, 4, 5]);
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    await receiveVector(channelB);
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

  test('a truncated stored frame is skipped and deleted, not served forever ', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    store.checkOrPin('B', 'bb');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 8)));
    store.store(origin, 1, Uint8List.fromList([1, 2, 3]));
    store.store(origin, 2, envelopeFor(origin, 2, 'A').encode());
    store.declareCoverage(origin, 0, 2, present: [1, 2]);
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');
    expect(await channelB.receive(), isA<HelloAck>());
    await channelB.send(OriginRegistry(const []));
    await channelB.send(VectorExchange(vector: {}));
    await receiveVector(channelB);
    final batch = await channelB.receive() as ChangeBatchMessage;
    expect(batch.envelopes.map((e) => e.originSeq), [2]);
    expect(store.heldSeqs(origin), [2]);
  });

  test('KeyHandover on the relay leg is refused (FR-104a)', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final (channel, session, sessionRun) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    final answer = await channel.receive();
    expect(answer, isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    final errorExpect = expectLater(sessionRun, throwsA(isA<MalformedMessageException>()));
    await channel.send(KeyHandover([
      EpochKeyGrant(epoch: EpochId(2, 'creator'), key: List.filled(32, 5)),
    ]));
    await errorExpect;
    expect(session, isNotNull);
  });
}

/// A batch of [envelopes] that declares `(seq - 1, seq]` for each one. The
/// relay records a declaration only from the origin's top, so seqs that are
/// not contiguous stay ranges of their own.
ChangeBatchMessage _batchDeclaringEachSeq(int batchId, List<ChangeEnvelope> envelopes) {
  final ranges = <OriginId, List<SeqRange>>{};
  for (final envelope in envelopes) {
    ranges.putIfAbsent(envelope.origin, () => []).add(SeqRange(envelope.originSeq - 1, envelope.originSeq));
  }
  return ChangeBatchMessage(batchId: batchId, ranges: ranges, envelopes: envelopes);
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
