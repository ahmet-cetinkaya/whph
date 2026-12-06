// Relay over TLS: a `whph-relays` invitation reaches the relay through a
// TLS-terminating proxy, the way Caddy or nginx with a certificate sit in front
// of a home relay. The proxy and its self-signed certificate live on loopback.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_invitation.dart';
import 'package:whph/core/application/features/sync/models/sync_run_report.dart';
import 'package:whph/core/application/features/sync/services/sync_engine_service.dart';
import 'package:whph/infrastructure/shared/features/sync/relay_sync_client.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support2/data_ops.dart';
import 'support2/lab.dart';

const int _tokenByte = 0x2b;
const int _relayKeyByte = 4;
const int _keyLength = 32;
const String _proxyHost = 'localhost';

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// Writes a fresh self-signed certificate for [_proxyHost] into [directory].
Future<({String certificatePath, String keyPath})> _selfSignedCertificate(Directory directory) async {
  final certificatePath = '${directory.path}/proxy.crt';
  final keyPath = '${directory.path}/proxy.key';
  final result = await Process.run('openssl', [
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', //
    '-subj', '/CN=$_proxyHost', '-addext', 'subjectAltName=DNS:$_proxyHost',
    '-keyout', keyPath, '-out', certificatePath,
  ]);
  if (result.exitCode != 0) throw StateError('openssl failed: ${result.stderr}');
  return (certificatePath: certificatePath, keyPath: keyPath);
}

/// Terminates TLS on loopback and forwards the plain bytes to [relayPort], like a reverse proxy.
Future<SecureServerSocket> _startTlsProxy(SecurityContext context, int relayPort) async {
  final proxy = await SecureServerSocket.bind(InternetAddress.loopbackIPv4, 0, context);
  proxy.listen((client) async {
    final upstream = await Socket.connect(InternetAddress.loopbackIPv4, relayPort);
    unawaited(client.cast<List<int>>().pipe(upstream).catchError((_) {}));
    unawaited(upstream.cast<List<int>>().pipe(client).catchError((_) {}));
    // A client that does not speak TLS fails its handshake here; a proxy drops it and keeps serving.
  }, onError: (_) {});
  return proxy;
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory certificateDirectory;
  late SecurityContext proxyContext;
  late Lab lab;
  late Directory relayState;
  late RelayServer relay;
  late SecureServerSocket proxy;
  late Uint8List fingerprint;
  late LabDevice a;
  late LabDevice b;

  final token = Uint8List.fromList(List.filled(_keyLength, _tokenByte));

  setUpAll(() async {
    certificateDirectory = await Directory.systemTemp.createTemp('whph-relay-tls-');
    final files = await _selfSignedCertificate(certificateDirectory);
    proxyContext = SecurityContext()
      ..useCertificateChain(files.certificatePath)
      ..usePrivateKey(files.keyPath);
    // The client keeps checking certificates and host names; it trusts the test certificate as an extra root.
    // Each test file runs in its own isolate, so this trust does not reach other files.
    SecurityContext.defaultContext.setTrustedCertificates(files.certificatePath);
  });

  tearDownAll(() async {
    await certificateDirectory.delete(recursive: true);
  });

  setUp(() async {
    lab = await Lab.create();
    relayState = await Directory.systemTemp.createTemp('whph-relay-tls-state-');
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
    proxy = await _startTlsProxy(proxyContext, relay.boundPort!);
    a = await lab.add('A');
    b = await lab.add('B', pairWith: a);
  });

  tearDown(() async {
    await proxy.close();
    await relay.stop();
    await lab.close();
    await relayState.delete(recursive: true);
  });

  SyncRelayConfig invitedRelay() =>
      SyncRelayInvitation.parse('whph-relays://$_proxyHost:${proxy.port}/${_hex(token)}#${_hex(fingerprint)}');

  SyncEngineService engineOf(LabDevice device) =>
      lab.engineOf(device, relayClient: RelaySyncClient(device: device.device));

  Future<SyncPeerReport> relayRun(SyncEngineService engine, SyncRelayConfig config) async {
    final report = await engine.syncAll();
    return report.peers.singleWhere((peer) => peer.memberId == config.peerId);
  }

  test('two devices converge through a TLS-terminating proxy from a whph-relays invitation', () async {
    final config = invitedRelay();
    expect(config.url, 'wss://$_proxyHost:${proxy.port}');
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

  test('a plain whph-relay invitation does not talk to a TLS proxy', () async {
    final config = SyncRelayInvitation.parse(
      'whph-relay://$_proxyHost:${proxy.port}/${_hex(token)}#${_hex(fingerprint)}',
    );
    await a.security.service.setRelay(config);
    await addNote(a, 'n1', 'from A');

    expect((await relayRun(engineOf(a), config)).result?.isComplete, isNot(isTrue));
  });
}
