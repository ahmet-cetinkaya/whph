import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:test/test.dart';
import 'package:whph_sync_core/src/model/wire_bytes.dart';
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

  Future<(SecureChannel, RelaySession, Future<void>)> connectClient({
    required RelayCredentials credentials,
    required GroupLog store,
    required String memberId,
    X25519KeyPair? clientKey,
    void Function(String line)? log,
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
    final session =
        RelaySession(channel: relayChannel, store: store, memberId: decoded.memberId, config: store.config, log: log);
    final sessionRun = session.run(decoded);
    await Future<void>.delayed(Duration.zero);
    return (clientHandshake.$1, session, sessionRun);
  }

  ChangeEnvelope envelopeFor(OriginId origin, int seq, String node, {int ciphertextBytes = 64}) => ChangeEnvelope(
        tbl: 'task',
        pk: 'row-$seq',
        col: 'title',
        hlc: Hlc.pack(1000, 1),
        node: node,
        origin: origin,
        originSeq: seq,
        epoch: EpochId(1, 'creator'),
        nonce: List.filled(24, 1),
        ciphertext: List.filled(ciphertextBytes, 9),
      );

  void storeCovers(GroupLog store, OriginId origin, int seq, int covers) {
    for (var from = seq - covers; from < seq; from++) {
      final writer = ByteWriter();
      _manifest(origin, from, seq).writeTo(writer);
      expect(store.storeManifest(origin, from, seq, writer.take()), ManifestOutcome.stored);
    }
  }

  /// Stores [envelope] with its cover, as a pushed batch leaves it.
  void storeCovered(GroupLog store, ChangeEnvelope envelope) {
    store.store(envelope.origin, envelope.originSeq, envelope.encode());
    storeCovers(store, envelope.origin, envelope.originSeq, 1);
  }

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
      manifests: _coversOf([envelopeFor(origin, 1, 'A')]),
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

  /// A session of member A on [store] that has pushed [batches], all acked.
  Future<SecureChannel> pushAcked(GroupLog store, List<ChangeBatchMessage> batches) async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final (channel, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A');
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    expect(await channel.receive(), isA<ChangeBatchMessage>(), reason: 'the end marker: nothing to serve');
    for (final batch in batches) {
      await channel.send(batch);
      expect(await channel.receive(), isA<BatchAck>());
    }
    return channel;
  }

  /// Pushes [batches] in one session of [store], in [group]. Every batch but
  /// the last is acked; the last ends the session as malformed, for [reason]
  /// when one is given, and leaves the envelope files and the index as they
  /// were.
  Future<void> expectLastBatchRefused(GroupLog store, Directory group, List<ChangeBatchMessage> batches,
      {String? reason}) async {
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
    final refused = expectLater(
        sessionRun, throwsA(isA<MalformedMessageException>().having((e) => e.message, 'message', reason ?? anything)));

    await channel.send(batches.last);
    await refused;

    expect(logFiles(group), before);
  }

  test('scattered seqs past the range cap of one origin are not kept', () async {
    final group = Directory('${tempDir.path}/g');
    final store = GroupLog(group, const RelayConfig());
    const perBatch = 128;
    final batchesToCap = const RelayConfig().maxRangesPerSeqSet ~/ perBatch;
    // Alternate seqs 1, 3, 5, ...: each one is a range of its own.
    ChangeBatchMessage alternateSeqs(int batchId) => _batchDeclaringEachSeq(batchId, [
          for (var i = 0; i < perBatch; i++) envelopeFor(originOf(2), 2 * (batchId * perBatch + i) + 1, 'A'),
        ]);

    final channel = await pushAcked(store, [for (var id = 0; id < batchesToCap; id++) alternateSeqs(id)]);
    final before = logFiles(group);
    await channel.send(alternateSeqs(batchesToCap));

    expect(await channel.receive(), isA<BatchAck>());
    expect(logFiles(group), before);
  });

  test('a full group range cap keeps scattered seqs out and lets a new origin upload', () async {
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig(maxRangesPerGroup: 3));
    // Seqs 1 and 3 are two ranges per origin, and the first one is free, so three origins fill the cap.
    ChangeBatchMessage twoRangesEach(int batchId, List<int> originBytes) => _batchDeclaringEachSeq(batchId, [
          for (final byte in originBytes) ...[envelopeFor(originOf(byte), 1, 'A'), envelopeFor(originOf(byte), 3, 'A')],
        ]);

    await pushAcked(store, [
      twoRangesEach(0, [2, 3, 4]),
      twoRangesEach(1, [5]),
    ]);

    expect(store.heldSeqs(originOf(5)), [1]);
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
      storeCovered(store, envelopeFor(first, seq, 'B'));
    }
    store.declareCoverage(first, 0, count, present: [for (var seq = 1; seq <= count; seq++) seq]);
    storeCovered(store, envelopeFor(second, 1, 'C'));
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
      manifests: _coversOf([envelopeFor(second, 2, 'C')]),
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

  test('manifest bytes alone push a session over the byte cap, and the batch changes no file', () async {
    final group = Directory('${tempDir.path}/g');
    final origin = originOf(2);
    final envelopeBytes = envelopeFor(origin, 1, 'A').encode().length;
    final store = GroupLog(group, RelayConfig(maxIngestBytesPerSession: envelopeBytes + 1000));
    // Ten manifests of about 130 bytes each pass the 1 000 bytes left.
    final batch = ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      envelopes: [envelopeFor(origin, 1, 'A')],
      manifests: [for (var to = 1; to <= 10; to++) _manifest(origin, 0, to)],
    );

    await expectLastBatchRefused(store, group, [batch], reason: 'per-session byte cap exceeded');
  });

  test('the batch whose new manifests pass the session cap changes no file, and held manifests do not count', () async {
    final group = Directory('${tempDir.path}/g');
    final store = GroupLog(group, const RelayConfig(maxIngestManifestsPerSession: 3));
    final origin = originOf(2);
    ChangeBatchMessage seqWithManifests(int seq, List<(int, int)> manifestRanges) => ChangeBatchMessage(
          batchId: seq,
          ranges: {
            origin: [SeqRange(seq - 1, seq)]
          },
          envelopes: [envelopeFor(origin, seq, 'A')],
          manifests: [for (final (from, to) in manifestRanges) _manifest(origin, from, to)],
        );

    await expectLastBatchRefused(
        store,
        group,
        [
          seqWithManifests(1, [(0, 1), (0, 2), (0, 3)]), // three new: the cap
          seqWithManifests(2, [(0, 2), (0, 3)]), // held already
          seqWithManifests(3, [(2, 3)]), // the fourth new one
        ],
        reason: 'per-session manifest cap exceeded');
  });

  test('a manifest past the origin cap that covers no bare envelope is dropped and the session goes on', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig(maxManifestsPerOrigin: 2));
    final lines = <String>[];
    final (channel, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A', log: lines.add);
    final origin = originOf(2);
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    expect(await channel.receive(), isA<ChangeBatchMessage>(), reason: 'the end marker');

    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 2)]
      },
      envelopes: [envelopeFor(origin, 1, 'A'), envelopeFor(origin, 2, 'A')],
      manifests: [_manifest(origin, 0, 1), _manifest(origin, 1, 2), _manifest(origin, 0, 2)],
    ));
    expect(await channel.receive(), isA<BatchAck>());

    expect(store.holdsManifest(origin, 0, 2), isFalse);
    expect(lines, contains('manifests-dropped count=1'));
  });

  test('manifests the log drops are counted in one manifests-dropped line', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    final lines = <String>[];
    final (channel, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'A', log: lines.add);
    final origin = originOf(2);
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    expect(await channel.receive(), isA<ChangeBatchMessage>(), reason: 'the end marker');

    // Six manifests cover seq 1; the cap keeps the first four. Copies of a
    // dropped one in the same batch are checked and counted once.
    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      envelopes: [envelopeFor(origin, 1, 'A')],
      manifests: [
        for (var to = 1; to <= 6; to++) _manifest(origin, 0, to),
        _manifest(origin, 0, 6),
        _manifest(origin, 0, 6)
      ],
    ));
    expect(await channel.receive(), isA<BatchAck>());

    expect(store.manifestsCovering(origin, 1), hasLength(4));
    expect(lines, contains('manifests-dropped count=2'));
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
      manifests: _coversOf([envelopeFor(origin, 1, 'A'), envelopeFor(origin, 2, 'A')]),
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
      manifests: _coversOf([envelopeFor(origin, 1, 'C')]),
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
      storeCovered(store, big);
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

  Future<List<ChangeBatchMessage>> pullAll(SecureChannel channel, int envelopeCount) async {
    expect(await channel.receive(), isA<HelloAck>());
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    await receiveVector(channel);
    final batches = <ChangeBatchMessage>[];
    var received = 0;
    while (received < envelopeCount) {
      final batch = await channel.receive() as ChangeBatchMessage;
      batches.add(batch);
      received += batch.envelopes.length;
      await channel.send(BatchAck(batch.batchId));
    }
    return batches;
  }

  bool carriesCoverOf(ChangeBatchMessage batch, int seq) =>
      batch.manifests.any((manifest) => manifest.fromSeq < seq && seq <= manifest.toSeq);

  test('a served batch carries at most the message limit of manifests and every seq still has a cover', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    store.checkOrPin('B', 'bb');
    final origin = originOf(7);
    final coversPerSeq = store.config.maxManifestsCoveringSeq;
    final seqCount = SyncLimits.maxBatchChanges ~/ coversPerSeq + 1;
    final seqs = [for (var i = 1; i <= seqCount; i++) i * coversPerSeq];
    for (final seq in seqs) {
      store.store(origin, seq, envelopeFor(origin, seq, 'A').encode());
      storeCovers(store, origin, seq, coversPerSeq);
    }
    store.declareCoverage(origin, 0, seqs.last, present: seqs);
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');

    final batches = await pullAll(channelB, seqs.length);

    expect(batches, hasLength(greaterThan(1)));
    for (final batch in batches) {
      expect(batch.manifests.length, lessThanOrEqualTo(SyncLimits.maxBatchChanges));
      for (final envelope in batch.envelopes) {
        expect(carriesCoverOf(batch, envelope.originSeq), isTrue, reason: 'seq ${envelope.originSeq} has a cover');
      }
    }
    expect([for (final batch in batches) ...batch.envelopes.map((e) => e.originSeq)], seqs);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a log stored under a higher cover cap serves each seq with at most the current cap of covers', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final directory = Directory('${tempDir.path}/g');
    final origin = originOf(8);
    final older = GroupLog(directory, const RelayConfig(maxManifestsCoveringSeq: 6));
    older.checkOrPin('B', 'bb');
    older.store(origin, 6, envelopeFor(origin, 6, 'A').encode());
    storeCovers(older, origin, 6, 6);
    older.declareCoverage(origin, 0, 6, present: [6]);
    older.persistIndex();
    final store = GroupLog(directory, const RelayConfig(maxManifestsCoveringSeq: 2));
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');

    final batches = await pullAll(channelB, 1);

    expect(batches.single.manifests, hasLength(2));
    expect(carriesCoverOf(batches.single, 6), isTrue);
  });

  test('an envelope whose covers pass the batch budget is served with the covers that fit, the next one later',
      () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    const covers = 400;
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig(maxManifestsCoveringSeq: covers));
    store.checkOrPin('B', 'bb');
    final origin = originOf(9);
    const seq = SyncLimits.maxBatchChanges; // leaves room below it for the longest span a manifest may have
    store.store(origin, seq, envelopeFor(origin, seq, 'A').encode());
    var coverBytes = 0;
    for (var span = seq - covers + 1; span <= seq; span++) {
      final writer = ByteWriter();
      _manifest(origin, seq - span, seq, hashCount: span).writeTo(writer);
      final bytes = writer.take();
      coverBytes += bytes.length;
      expect(store.storeManifest(origin, seq - span, seq, bytes), ManifestOutcome.stored);
    }
    const next = seq + 1;
    store.store(origin, next, envelopeFor(origin, next, 'A', ciphertextBytes: SyncLimits.maxValueBytes).encode());
    storeCovers(store, origin, next, 1);
    store.declareCoverage(origin, 0, next, present: [seq, next]);
    expect(coverBytes, greaterThan(SyncLimits.maxFrameBytes), reason: 'all covers together cannot fit one frame');
    final (channelB, _, _) = await connectClient(credentials: credentials, store: store, memberId: 'B');

    final batches = await pullAll(channelB, 2);

    expect([
      for (final batch in batches) batch.envelopes.map((e) => e.originSeq).toList()
    ], [
      [seq],
      [next]
    ]);
    expect(batches.first.manifests, hasLength(inInclusiveRange(1, covers - 1)));
    expect(batches.first.manifests.every((m) => m.fromSeq < seq && seq <= m.toSeq), isTrue);
    expect(carriesCoverOf(batches.last, next), isTrue);
    for (final batch in batches) {
      expect(SyncCodec.encode(batch).length, lessThanOrEqualTo(SyncLimits.maxFrameBytes));
    }
  });

  test('a truncated stored frame is skipped and deleted, not served forever ', () async {
    final credentials = RelayCredentials(staticKeyHex: bytesToHex(await _staticKey()), tokens: {tokenHex});
    final store = GroupLog(Directory('${tempDir.path}/g'), const RelayConfig());
    store.checkOrPin('B', 'bb');
    final origin = OriginId(Uint8List.fromList(List.filled(16, 8)));
    store.store(origin, 1, Uint8List.fromList([1, 2, 3]));
    storeCovered(store, envelopeFor(origin, 2, 'A'));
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
  return ChangeBatchMessage(batchId: batchId, ranges: ranges, manifests: _coversOf(envelopes), envelopes: envelopes);
}

/// One manifest per envelope, as a client sends every envelope with its cover.
List<OriginManifest> _coversOf(List<ChangeEnvelope> envelopes) =>
    [for (final e in envelopes) _manifest(e.origin, e.originSeq - 1, e.originSeq)];

Future<Uint8List> _staticKey() async =>
    (await X25519KeyPair.fromPrivateKey(Uint8List.fromList(List.filled(32, 3)))).exportPrivateKey();

String bytesToHex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

OriginManifest _manifest(OriginId origin, int from, int to, {int hashCount = 1}) => OriginManifest(
      origin: origin,
      fromSeq: from,
      toSeq: to,
      hashes: List.generate(hashCount, (_) => Uint8List(32)),
      sig: Uint8List(64),
    );
