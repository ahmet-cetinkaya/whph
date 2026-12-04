/// The relay leg of `AsyncSyncSession`: a device syncs with a real relay log
/// (`GroupLog`, `RelaySession`) over an in-memory transport. The relay's
/// admission by token and the socket framing are covered by the other tests here.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

// The engine test helpers live with the core tests; this package only borrows them.
import '../../whph_sync_core/test/session/session_test_support.dart';

const _tokenByte = 9;

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

final class _Relay {
  _Relay(Directory directory) : store = GroupLog(directory, const RelayConfig());

  final GroupLog store;
  final Uint8List token = Uint8List.fromList(List.filled(32, _tokenByte));
  late final X25519KeyPair key;

  static Future<_Relay> open(Directory directory) async => _Relay(directory).._init(await _key());

  static Future<X25519KeyPair> _key() => X25519KeyPair.fromPrivateKey(Uint8List.fromList(List.filled(32, 3)));

  void _init(X25519KeyPair pair) => key = pair;

  RelayEndpoint endpoint({
    Uint8List? pinnedFingerprint,
    int? maxEnvelopes,
    bool allowRestoreSwitch = true,
  }) =>
      RelayEndpoint(
        pinnedFingerprint: pinnedFingerprint ?? x25519Fingerprint(key.publicKey),
        token: token,
        peerId: 'relay:test',
        maxEnvelopesPerSession: maxEnvelopes ?? RelayEndpoint.defaultMaxEnvelopesPerSession,
        allowRestoreSwitch: allowRestoreSwitch,
      );

  /// Runs one client session of [device] against the relay log.
  Future<SessionResult> sync(SyncDevice device, {RelayEndpoint? endpoint}) async {
    final (clientEnd, relayEnd) = InMemoryTransport.pair();
    final relaySide = _serve(relayEnd);
    final result = await InMemoryAsyncSessionDevice(device)
        .initiateRelay(clientEnd, endpoint ?? this.endpoint())
        .whenComplete(clientEnd.close);
    await relaySide;
    return result;
  }

  Future<void> _serve(ISyncTransport transport) async {
    try {
      final (channel, helloBytes) = await SecureChannel.handshake(
        transport: transport,
        initiator: false,
        staticKey: key,
        acceptRemoteStatic: (_) => true,
      );
      final presented = helloBytes!.sublist(helloBytes.length - 32);
      expect(presented, token);
      final hello = SyncCodec.decode(helloBytes.sublist(0, helloBytes.length - 32)) as Hello;
      store.checkOrPin(hello.memberId, _hex(channel.remoteStatic));
      await RelaySession(channel: channel, store: store, memberId: hello.memberId).run(hello);
    } on TransportClosedException {
      // The client closed: the normal end of a session.
    } on SyncCryptoException {
      // The client refused the relay's key during the handshake.
    }
  }
}

void main() {
  late Directory tempDir;
  late _Relay relay;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('relay-client-');
    relay = await _Relay.open(Directory('${tempDir.path}/g'));
  });

  tearDown(() => tempDir.delete(recursive: true));

  Future<List<SyncDevice>> pair(int count, {SyncEngineConfig? config}) async {
    final clock = TestClock();
    final devices = [
      for (var i = 0; i < count; i++) await newDevice('D$i', seed: 900 + i, clock: clock, config: config),
    ];
    await pairAll(devices);
    return devices;
  }

  test('two devices that are never online together converge through the relay', () async {
    final [a, b] = await pair(2);
    createRow(a, 'r1', 'one');
    createRow(a, 'r2', 'two');

    expect(await relay.sync(a), isComplete);
    expect(await relay.sync(b), isComplete);

    expect(content(b.store), content(a.store));
    expect(content(b.store), isNotEmpty);
    expect(await relay.sync(a), isComplete, reason: 'nothing comes back to its author');
    expect(await relay.sync(b), isComplete);
  });

  test('a session with nothing to send on either side completes', () async {
    final [a, _] = await pair(2);
    expect(await relay.sync(a), isComplete);
    expect(await relay.sync(a), isComplete);
  });

  test('a relay key that is not the pinned one is refused before the token is sent', () async {
    final [a, _] = await pair(2);
    final other = await X25519KeyPair.generate();

    final result = await relay.sync(a, endpoint: relay.endpoint(pinnedFingerprint: x25519Fingerprint(other.publicKey)));

    expect(result, isA<SessionFailed>().having((r) => r.category, 'category', SessionFailure.notAuthorized));
    expect(relay.store.registrations, isEmpty);
  });

  test('data that reached a device by LAN is relayed on to a third device', () async {
    final [a, b, c] = await pair(3);
    createRow(a, 'r1', 'one');
    await InMemoryAsyncSessionDevice.syncPair(InMemoryAsyncSessionDevice(a), InMemoryAsyncSessionDevice(b));
    expect(content(b.store), content(a.store));

    expect(await relay.sync(b), isComplete);
    expect(await relay.sync(c), isComplete);

    expect(content(c.store)['task/r1/title'], isNotNull, reason: 'a row authored by a, relayed by b');
    expect(content(c.store, security: false), content(a.store, security: false));
  });

  test('an upload larger than the session budget finishes over several sessions', () async {
    final [a, b] = await pair(2, config: testConfig(maxBatchChanges: 10));
    for (var i = 0; i < 40; i++) {
      createRow(a, 'r$i', 'title $i');
    }
    // b is already a known member of the relay: the budget is what this test is about.
    expect(await relay.sync(b), isComplete);
    final small = relay.endpoint(maxEnvelopes: 25);

    var sessions = 0;
    do {
      expect(await relay.sync(a, endpoint: small), isComplete);
      sessions++;
    } while (relay.store.topOf(a.store.localOrigin) < a.store.nextSeq - 1 && sessions < 10);

    expect(sessions, greaterThan(1), reason: 'one session could not carry it all');
    expect(await relay.sync(b), isComplete);
    expect(content(b.store), content(a.store));
  });

  /// A relay log that claims more seqs of [device]'s own origin than it ever wrote.
  void claimAhead(SyncDevice device) {
    const claimed = 500;
    final origin = device.store.localOrigin;
    for (var seq = 1; seq <= claimed; seq++) {
      relay.store.store(origin, seq, Uint8List.fromList(List.filled(40, 7)));
    }
    relay.store.declareCoverage(origin, 0, claimed, present: [for (var seq = 1; seq <= claimed; seq++) seq]);
  }

  test('a relay vector ahead of the device does not switch its origin when the app forbids it', () async {
    final [a, _] = await pair(2);
    final origin = a.store.localOrigin;
    claimAhead(a);

    final result = await relay.sync(a, endpoint: relay.endpoint(allowRestoreSwitch: false));

    expect(result, isA<SessionFailed>().having((r) => r.category, 'category', SessionFailure.restoreDetected));
    expect(a.store.localOrigin, origin);
  });

  test('a relay vector ahead of the device switches its origin when the app allows it', () async {
    final [a, _] = await pair(2);
    final origin = a.store.localOrigin;
    claimAhead(a);

    final result = await relay.sync(a);

    expect(result, isA<SessionFailed>().having((r) => r.category, 'category', SessionFailure.restoreDetected));
    expect(a.store.localOrigin, isNot(origin));
  });

  test('a relay session sends no key handover, no epochs, no refetch and a generic device name', () async {
    final [a, _] = await pair(2);
    createRow(a, 'r1', 'one');
    final (clientEnd, relayEnd) = InMemoryTransport.pair();
    final client = InMemoryAsyncSessionDevice(a).initiateRelay(clientEnd, relay.endpoint());

    final (channel, helloBytes) = await SecureChannel.handshake(
      transport: relayEnd,
      initiator: false,
      staticKey: relay.key,
      acceptRemoteStatic: (_) => true,
    );
    final hello = SyncCodec.decode(helloBytes!.sublist(0, helloBytes.length - 32)) as Hello;
    expect(hello.deviceName, AsyncSyncSession.relayDeviceName);
    expect(hello.memberId, a.memberId, reason: 'the relay pins the member id');
    await channel.send(answerHello(
        local: Hello.current(appVersion: 'relay', memberId: 'relay', deviceName: 'r', wallMs: 0), remote: hello));
    await channel.send(OriginRegistry(const []));
    await channel.send(VectorExchange(vector: const {}));
    await channel.send(ChangeBatchMessage(batchId: 0, ranges: const {}));

    final received = <SyncMessage>[];
    while (!clientIsDone(received)) {
      final message = await channel.receive();
      received.add(message);
      if (message is ChangeBatchMessage) await channel.send(BatchAck(message.batchId));
    }
    expect(await client, isComplete);
    expect(received.whereType<KeyHandover>(), isEmpty);
    final vector = received.whereType<VectorExchange>().single;
    expect(vector.heldEpochs, isEmpty);
    expect(vector.refetch, isEmpty);
    expect(received.whereType<ChangeBatchMessage>().expand((b) => b.envelopes), isNotEmpty, reason: 'the upload');
  });
}

/// The client's own end marker (an empty batch) has arrived.
bool clientIsDone(List<SyncMessage> received) =>
    received.whereType<ChangeBatchMessage>().any((b) => b.envelopes.isEmpty && b.ranges.isEmpty);
