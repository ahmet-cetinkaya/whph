@Tags(['container'])
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'support_client.dart';

/// Protocol-level checks against a RUNNING relay container, over a real WebSocket.
///
/// Skipped unless `WHPH_RELAY_PORT`, `WHPH_RELAY_TOKEN` and `WHPH_RELAY_FINGERPRINT` are set.
/// `tool/run_container_e2e.sh` starts a throwaway container and sets them. When
/// `WHPH_RELAY_RESTART_COMMAND` is set (for example `docker restart relaytest-e2e`), the
/// restart test runs it between a push and the receive.
void main() {
  final environment = Platform.environment;
  final port = int.tryParse(environment['WHPH_RELAY_PORT'] ?? '');
  final tokenHex = environment['WHPH_RELAY_TOKEN'];
  final fingerprintHex = environment['WHPH_RELAY_FINGERPRINT'];
  final restartCommand = environment['WHPH_RELAY_RESTART_COMMAND'];
  final skipReason = port == null || tokenHex == null || fingerprintHex == null
      ? 'set WHPH_RELAY_PORT, WHPH_RELAY_TOKEN and WHPH_RELAY_FINGERPRINT (see tool/run_container_e2e.sh)'
      : null;

  Uint8List fromHex(String text) =>
      Uint8List.fromList([for (var i = 0; i < text.length; i += 2) int.parse(text.substring(i, i + 2), radix: 16)]);

  // A fresh member name per run, so a rerun against the same container never meets an old pin.
  final runId = Random.secure().nextInt(1 << 30).toRadixString(16);
  final memberKeys = <String, X25519KeyPair>{};

  Future<SecureChannel> connect(String member, {String? token, String? pinnedFingerprint}) async {
    final transport = await ClientWebSocketTransport.connect(port!);
    final hello =
        SyncCodec.encode(Hello.current(appVersion: 'e2e', memberId: '$member-$runId', deviceName: 'e2e', wallMs: 0));
    final pinned = fromHex(pinnedFingerprint ?? fingerprintHex!);
    final key = memberKeys['$member-$runId'] ??= await X25519KeyPair.generate();
    final (channel, _) = await SecureChannel.handshake(
      transport: transport,
      initiator: true,
      staticKey: key,
      acceptRemoteStatic: (remote) => constantTimeEquals(x25519Fingerprint(remote), pinned),
      hello: Uint8List.fromList([...hello, ...fromHex(token ?? tokenHex!)]),
    );
    final answer = await channel.receive();
    if (answer is! HelloAck) throw StateError('expected HelloAck, got ${answer.runtimeType}');
    return channel;
  }

  Future<VectorExchange> exchangeVector(SecureChannel channel) async {
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: {}));
    return receiveVector(channel);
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

  /// Registers [member], then pushes one envelope as it and closes.
  Future<void> push(String member, OriginId origin) async {
    final channel = await connect(member);
    await exchangeVector(channel);
    await channel.send(ChangeBatchMessage(
      batchId: 0,
      ranges: {
        origin: [SeqRange(0, 1)]
      },
      manifests: [
        OriginManifest(origin: origin, fromSeq: 0, toSeq: 1, hashes: [Uint8List(32)], sig: Uint8List(64))
      ],
      envelopes: [envelope(origin, 1, '$member-$runId')],
    ));
    // The relay may serve other members' pending batches first; answer them until it confirms ours.
    var message = await channel.receive();
    while (message is ChangeBatchMessage) {
      await channel.send(BatchAck(message.batchId));
      message = await channel.receive();
    }
    expect(message, isA<BatchAck>(), reason: 'the relay confirms it stored the batch');
    await channel.close();
  }

  /// Everything the relay serves [member] until its empty end marker, acknowledging each batch.
  Future<List<ChangeEnvelope>> receiveAll(String member) async {
    final channel = await connect(member);
    await exchangeVector(channel);
    final received = <ChangeEnvelope>[];
    while (true) {
      final batch = await channel.receive() as ChangeBatchMessage;
      await channel.send(BatchAck(batch.batchId));
      if (batch.envelopes.isEmpty) break;
      received.addAll(batch.envelopes);
    }
    await channel.close();
    return received;
  }

  OriginId newOrigin() => OriginId(Uint8List.fromList(List.generate(16, (_) => Random.secure().nextInt(256))));

  test('health endpoint answers 200', () async {
    final client = HttpClient();
    try {
      final response = await (await client.get('127.0.0.1', port!, '/health')).close();
      await response.drain<void>();
      expect(response.statusCode, 200);
    } finally {
      client.close();
    }
  }, skip: skipReason);

  test('device A pushes, device B receives it', () async {
    final receiver = await connect('b');
    await exchangeVector(receiver); // pins B before A pushes, as a paired device would be
    await receiver.close();

    await push('a', newOrigin());
    final batch = await receiveAll('b');
    expect(batch.map((e) => e.node), contains('a-$runId'));
  }, skip: skipReason);

  test('a wrong token is refused', () async {
    await expectLater(connect('rogue', token: '00' * 32), throwsA(anything));
  }, skip: skipReason);

  test('a wrong relay fingerprint is refused by the client pin', () async {
    await expectLater(connect('pinned', pinnedFingerprint: 'ab' * 32), throwsA(isA<SyncCryptoException>()));
  }, skip: skipReason);

  test('data pushed before a container restart is delivered after it', () async {
    final receiver = await connect('c');
    await exchangeVector(receiver);
    await receiver.close();
    await push('d', newOrigin());

    final result = await Process.run('sh', ['-c', restartCommand!]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    for (var attempt = 0; attempt < 30; attempt++) {
      try {
        final probe = await HttpClient().get('127.0.0.1', port!, '/health');
        final response = await probe.close();
        await response.drain<void>();
        if (response.statusCode == 200) break;
      } on Object {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }

    final batch = await receiveAll('c');
    expect(batch.map((e) => e.node), contains('d-$runId'));
  }, skip: skipReason ?? (restartCommand == null ? 'set WHPH_RELAY_RESTART_COMMAND to test a restart' : null));
}
