// Relay acceptance: real Drift devices and the real SyncEngineService reach a
// real relay server over loopback WebSockets (no windows, no external network).
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';
import 'package:whph/core/application/features/sync/models/sync_result_category.dart';
import 'package:whph/core/application/features/sync/models/sync_run_report.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_relay_client.dart';
import 'package:whph/core/application/features/sync/services/sync_engine_service.dart';
import 'package:whph/infrastructure/shared/features/sync/relay_sync_client.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import '../../infrastructure/shared/features/sync/sync_app_test_support.dart';
import 'package:whph/infrastructure/persistence/features/sync/repositories/drift_sync_peer_status_store.dart';
import 'support2/data_ops.dart';
import 'support2/lab.dart';

const int _tokenByte = 0x2a;
const int _relayKeyByte = 3;
const int _keyLength = 32;

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Lab lab;
  late Directory relayState;
  late RelayServer relay;
  late Uint8List fingerprint;
  late LabDevice a;
  late LabDevice b;

  final token = Uint8List.fromList(List.filled(_keyLength, _tokenByte));

  setUp(() async {
    lab = await Lab.create();
    relayState = await Directory.systemTemp.createTemp('whph-relay-acceptance-');
    final relayKey = Uint8List.fromList(List.filled(_keyLength, _relayKeyByte));
    fingerprint = x25519Fingerprint((await X25519KeyPair.fromPrivateKey(relayKey)).publicKey);
    relay = RelayServer(
      credentials: RelayCredentials(staticKeyHex: _hex(relayKey), tokens: {_hex(token)}),
      stateDirectory: relayState,
      config: const RelayConfig(minSecondsBetweenHandshakesPerSource: 0),
      port: 0,
      bindAddress: InternetAddress.loopbackIPv4,
    );
    await relay.start();
    a = await lab.add('A');
    b = await lab.add('B', pairWith: a);
  });

  tearDown(() async {
    await relay.stop();
    await lab.close();
    await relayState.delete(recursive: true);
  });

  SyncRelayConfig relayConfig({Uint8List? pinnedFingerprint, Uint8List? groupToken}) => SyncRelayConfig(
        url: 'ws://127.0.0.1:${relay.boundPort}',
        token: groupToken ?? token,
        fingerprint: pinnedFingerprint ?? fingerprint,
      );

  SyncEngineService engineOf(LabDevice device, {ISyncRelayClient? client}) =>
      lab.engineOf(device, relayClient: client ?? RelaySyncClient(device: device.device));

  Future<SyncPeerReport> relayRun(SyncEngineService engine, SyncRelayConfig config) async {
    final report = await engine.syncAll();
    return report.peers.singleWhere((peer) => peer.memberId == config.peerId);
  }

  test('two devices that are never online together converge through the relay', () async {
    final config = relayConfig();
    await a.security.service.setRelay(config);
    await b.security.service.setRelay(config);
    final engineA = engineOf(a);
    final engineB = engineOf(b);

    await addNote(a, 'n1', 'from A');
    expect((await relayRun(engineA, config)).result?.isComplete, isTrue);
    await addNote(b, 'n2', 'from B');
    expect((await relayRun(engineB, config)).result?.isComplete, isTrue);
    expect((await relayRun(engineA, config)).result?.isComplete, isTrue);

    expect(await sameContent([a, b]), isTrue, reason: await contentDiff(a, b));
    expect(await liveNoteIds(a), {'n1', 'n2'});
  });

  test('removing the relay leaves the LAN sync with the other devices working', () async {
    final config = relayConfig();
    await a.security.service.setRelay(config);
    final engineA = engineOf(a);
    await addNote(a, 'n1', 'before');
    expect((await relayRun(engineA, config)).result?.isComplete, isTrue);

    await a.security.service.setRelay(null);
    final report = await engineA.syncAll();

    expect(report.peers.map((peer) => peer.memberId), [b.memberId]);
    await addNote(a, 'n2', 'after');
    expect((await lab.engineSync(a, b)).result?.isComplete, isTrue);
    expect(await liveNoteIds(b), {'n1', 'n2'});
  });

  test('removing the relay clears its config, its restore flag, its gaps and its status row', () async {
    final config = relayConfig();
    await a.security.service.setRelay(config);
    final engine = lab.engineOf(a,
        relayClient: _GapRelay({
          OriginId.fromHex(await b.origin()): [SeqRange(0, 5)]
        }));
    await engine.syncPeer(config.peerId);
    await a.security.service.setRelayRestoreSwitchUsed(true);
    final status = DriftSyncPeerStatusStore(a.db.db);
    expect(await status.read(config.peerId), isNotNull);
    expect(engine.relayLost, isNotEmpty);

    await engine.removeRelay();

    expect(a.security.service.relay, isNull);
    expect((await a.security.keyStore.readKeyFile())!.relay, isNull);
    expect(await status.read(config.peerId), isNull);
    expect(engine.relayLost, isEmpty);
    expect(
        (await lab.engineOf(a, relayClient: _GapRelay(const {})).syncAll()).peers.map((p) => p.memberId), [b.memberId]);

    await a.security.service.setRelay(config);
    expect(a.security.service.relay!.restoreSwitchUsed, isFalse, reason: 'a relay added again starts clean');
  });

  test('a relay with another key than the pinned one gets no token and no data', () async {
    final config = relayConfig(pinnedFingerprint: Uint8List.fromList(List.filled(_keyLength, 9)));
    await a.security.service.setRelay(config);
    await addNote(a, 'n1', 'secret');

    final outcome = await relayRun(engineOf(a), config);

    expect(outcome.result, isA<SessionFailed>().having((r) => r.category, 'category', SessionFailure.notAuthorized));
    expect(outcome.category, SyncResultCategory.needsRepairing);
    expect(_groupFilesUnder(relayState), isEmpty, reason: 'nothing of this session reached the relay');
  });

  test('a relay session never carries the epoch keys to the relay', () async {
    final config = relayConfig();
    await a.security.service.setRelay(config);
    await addNote(a, 'n1', 'x');
    await relayRun(engineOf(a), config);

    final keys = (await a.security.keyStore.readKeyFile())!.snapshot.epochKeys.values;
    expect(keys, isNotEmpty);
    final stored = [for (final file in _groupFilesUnder(relayState)) file.readAsBytesSync()];
    expect(stored, isNotEmpty, reason: 'the relay stored the batch');
    for (final key in keys) {
      for (final bytes in stored) {
        expect(_contains(bytes, key), isFalse);
      }
    }
  });

  test('a relay that never answers ends the session within the frame timeout', () async {
    final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final held = <WebSocket>[];
    silent.listen((request) async => held.add(await WebSocketTransformer.upgrade(request)));
    final config = SyncRelayConfig(url: 'ws://127.0.0.1:${silent.port}', token: token, fingerprint: fingerprint);
    await a.security.service.setRelay(config);
    final client = RelaySyncClient(device: a.device, firstFrameTimeout: const Duration(milliseconds: 300));

    final stopwatch = Stopwatch()..start();
    final outcome = await relayRun(engineOf(a, client: client), config);
    stopwatch.stop();

    expect(outcome.result, isA<SessionFailed>());
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
    for (final socket in held) {
      await socket.close();
    }
    await silent.close(force: true);
  });

  test('the one allowed restore switch from the relay is kept across restarts until a LAN session ran', () async {
    final connector = LoopbackConnector()..responder = b.respond;
    final config = relayConfig();
    await a.security.service.setRelay(config);
    await a.security.peerStates.saveAddresses(b.memberId, [loopbackAddress]);

    await lab.engineOf(a, connector: connector, relayClient: _RestoreRelay()).syncPeer(config.peerId);
    expect(a.security.service.relay!.restoreSwitchUsed, isTrue);
    expect((await a.security.keyStore.readKeyFile())!.relay!.restoreSwitchUsed, isTrue,
        reason: 'it is in the key file');
    expect(a.security.service.relay!.toEndpoint().allowRestoreSwitch, isFalse);

    await lab.engineOf(a, connector: connector, relayClient: _RestoreRelay()).syncPeer(b.memberId);
    await connector.settle();
    expect(a.security.service.relay!.restoreSwitchUsed, isFalse);
  });

  test('data held for missing epoch keys shows as new keys pending until a LAN session ran', () async {
    final connector = LoopbackConnector()..responder = b.respond;
    final config = relayConfig();
    final engine = lab.engineOf(a, connector: connector, relayClient: _HeldForKeysRelay());
    await a.security.service.setRelay(config);
    await a.security.peerStates.saveAddresses(b.memberId, [loopbackAddress]);

    await engine.syncPeer(config.peerId);
    expect(engine.relayNewKeysPending, isTrue);

    await engine.syncPeer(b.memberId);
    await connector.settle();
    expect(engine.relayNewKeysPending, isFalse);
  });

  test('a relay gap clears once a LAN session leaves this device holding the range', () async {
    await addNote(b, 'n1', 'from B');
    final origin = OriginId.fromHex(await b.origin());
    final filled = SeqRange(0, 1);
    final beyond = SeqRange(0, 999);
    final connector = LoopbackConnector()..responder = b.respond;
    final engine = lab.engineOf(a,
        connector: connector,
        relayClient: _GapRelay({
          origin: [filled, beyond]
        }));
    final config = relayConfig();
    await a.security.service.setRelay(config);
    await a.security.peerStates.saveAddresses(b.memberId, [loopbackAddress]);

    await engine.syncPeer(config.peerId);
    expect(engine.relayLost[origin], [filled, beyond]);

    await engine.syncPeer(b.memberId);
    await connector.settle();

    expect(engine.relayLost[origin], [beyond]);
  });
}

class _HeldForKeysRelay implements ISyncRelayClient {
  @override
  Future<SessionResult> sync(SyncRelayConfig relay) async =>
      SessionComplete(SessionStats()..heldMissingKey = 3, relay.peerId);
}

class _RestoreRelay implements ISyncRelayClient {
  @override
  Future<SessionResult> sync(SyncRelayConfig relay) async =>
      SessionFailed(SessionStats(), relay.peerId, SessionFailure.restoreDetected);
}

class _GapRelay implements ISyncRelayClient {
  final Map<OriginId, List<SeqRange>> lost;
  _GapRelay(this.lost);

  @override
  Future<SessionResult> sync(SyncRelayConfig relay) async =>
      SessionComplete(SessionStats()..relayLost = lost, relay.peerId);
}

/// The files of every group under the relay's [stateDirectory]. The relay's lock file at the root holds no group data.
List<File> _groupFilesUnder(Directory stateDirectory) => [
      for (final group in stateDirectory.listSync().whereType<Directory>())
        for (final entity in group.listSync(recursive: true))
          if (entity is File) entity,
    ];

bool _contains(Uint8List haystack, Iterable<int> needle) {
  final pattern = needle.toList();
  for (var start = 0; start + pattern.length <= haystack.length; start++) {
    var matches = true;
    for (var i = 0; i < pattern.length && matches; i++) {
      matches = haystack[start + i] == pattern[i];
    }
    if (matches) return true;
  }
  return false;
}
