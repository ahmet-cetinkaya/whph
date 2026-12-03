// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:whph_sync_core/src/model/wire_bytes.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'group_log.dart';
import 'owner_only.dart';
import 'relay_config.dart';
import 'web_socket_transport.dart';

/// Receives one log line: a reason category plus counts, never tokens, keys
/// or envelope content (FR-109).
typedef RelayLogSink = void Function(String line);

/// Returns the pacing key for [addressStr]: IPv6 keyed on the /64 prefix,
/// IPv4 (and non-IP strings) returned unchanged.
String pacingKeyOf(String addressStr) {
  final addr = InternetAddress.tryParse(addressStr);
  if (addr == null) return addressStr;
  if (addr.type == InternetAddressType.IPv6) {
    final raw = addr.rawAddress;
    if (raw.length == 16) {
      const digits = '0123456789abcdef';
      final sb = StringBuffer('ipv6:');
      for (var i = 0; i < 8; i++) {
        final b = raw[i];
        sb.write(digits[(b >> 4) & 0xF]);
        sb.write(digits[b & 0xF]);
        if (i % 2 == 1 && i < 7) sb.write(':');
      }
      return sb.toString();
    }
  }
  return addressStr;
}

/// The relay's WebSocket endpoint (FR-101, FR-109): one sync path plus
/// `/health`, nothing else.
///
/// Per connection the relay terminates a Noise `XX` session with its own
/// static key (the client pins the fingerprint, FR-121), authenticates the
/// group token carried beside the client's `Hello` in handshake message 3
/// (FR-103), pins member id → client static (drain defense), and then runs
/// the store-and-forward session protocol (FR-104, FR-104a): registry and
/// vector frames are answered honestly from group log state; `KeyHandover` is
/// refused (the relay leg never carries key material); inbound batch
/// envelopes and their manifests are stored in the group log; stored
/// envelopes are streamed back above the member's cursor and acked (FR-106).
final class RelayServer {
  RelayServer({
    required this.credentials,
    required this.stateDirectory,
    this.config = const RelayConfig(),
    this.port = 8787,
    this.bindAddress,
    this.log,
  }) {
    stateDirectory.createSync(recursive: true);
    restrictToOwner(stateDirectory);
  }

  final RelayCredentials credentials;
  final Directory stateDirectory;
  final RelayConfig config;
  final int port;
  final InternetAddress? bindAddress;
  final RelayLogSink? log;

  HttpServer? _server;
  Timer? _sweepTimer;
  int _activeTotal = 0;
  final _perSource = <String, int>{};
  final _lastHandshakePerSource = <String, DateTime>{};
  final _stores = <String, GroupLog>{};

  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;

  Future<void> start() async {
    if (_server != null) return;
    _openExistingGroups();
    final server = await HttpServer.bind(bindAddress ?? InternetAddress.anyIPv6, port);
    _server = server;
    unawaited(_serve(server));
    sweepNow();
    _sweepTimer = Timer.periodic(const Duration(hours: 6), (_) => sweepNow());
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _sweepTimer?.cancel();
    await server?.close(force: true);
  }

  /// Runs the dormancy and idle sweep over every group (FR-107,
  /// FR-110), including groups not seen since the last restart.
  void sweepNow() {
    for (final store in _stores.values) {
      store.sweep();
    }
  }

  // --- HTTP layer ------------------------------------------------------------

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handleRequest(request));
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final rawSource = request.connectionInfo?.remoteAddress.address ?? '';
    final source = pacingKeyOf(rawSource);
    try {
      if (request.uri.path == '/health') {
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
        return;
      }
      if (request.uri.path != '/sync' || !WebSocketTransformer.isUpgradeRequest(request)) {
        return _refuse(request, HttpStatus.notFound, 'not-found');
      }
      if (!_tryAdmit(source)) return _refuse(request, HttpStatus.serviceUnavailable, 'connection-limit');
      try {
        if (!_handshakeAdmitted(source)) return _refuse(request, HttpStatus.tooManyRequests, 'handshake-pacing');
        final transport = await RelayWebSocketTransport.accept(
          request,
          firstFrameTimeout: config.firstFrameTimeout,
          idleFrameTimeout: config.idleFrameTimeout,
          sessionDeadline: config.sessionDeadline,
        );
        if (transport == null) return _log('refused reason=bad-upgrade');
        await _serveTransport(transport);
      } finally {
        _release(source);
      }
    } on Object catch (e) {
      _log('connection-error type=${e.runtimeType}');
    }
  }

  void _refuse(HttpRequest request, int status, String reason) {
    _log('refused reason=$reason');
    request.response.statusCode = status;
    request.response.close().ignore();
  }

  // --- Connection admission (FR-103) ------------------------------------------

  bool _tryAdmit(String source) {
    if (_activeTotal >= config.maxConcurrentConnections) return false;
    if ((_perSource[source] ?? 0) >= config.maxConnectionsPerSource) return false;
    _activeTotal++;
    _perSource[source] = (_perSource[source] ?? 0) + 1;
    return true;
  }

  void _release(String source) {
    _activeTotal--;
    final count = _perSource[source] ?? 0;
    if (count <= 1) {
      _perSource.remove(source);
    } else {
      _perSource[source] = count - 1;
    }
  }

  bool _handshakeAdmitted(String source) {
    final now = DateTime.now();
    final last = _lastHandshakePerSource[source];
    if (last != null && now.difference(last).inSeconds < config.minSecondsBetweenHandshakesPerSource) {
      return false;
    }
    _lastHandshakePerSource.remove(source);
    _lastHandshakePerSource[source] = now;
    while (_lastHandshakePerSource.length > config.maxTrackedSources) {
      _lastHandshakePerSource.remove(_lastHandshakePerSource.keys.first);
    }
    return true;
  }

  // --- Per-connection session (FR-104, FR-104a) --------------------------------

  Future<void> _serveTransport(RelayWebSocketTransport transport) async {
    try {
      await _runSession(transport);
    } finally {
      await transport.close();
    }
  }

  Future<void> _runSession(RelayWebSocketTransport transport) async {
    final staticKey = await X25519KeyPair.fromPrivateKey(_hexDecode(credentials.staticKeyHex));
    final SecureChannel channel;
    final Uint8List? clientHelloBytes;
    try {
      (channel, clientHelloBytes) = await SecureChannel.handshake(
        transport: transport,
        initiator: false,
        staticKey: staticKey,
        acceptRemoteStatic: (_) => true,
      );
    } on Object catch (e) {
      _log('refused reason=handshake type=${e.runtimeType}');
      return;
    }

    try {
      final admitted = _admit(channel, clientHelloBytes);
      if (admitted == null) return;
      transport.acknowledgeAdmission();
      final (hello, store) = admitted;
      final session = RelaySession(channel: channel, store: store, memberId: hello.memberId, config: config);
      try {
        await session.run(hello);
        _log('session-complete envelopes-in=${session.ingestedEnvelopes}');
      } on Object catch (e) {
        _log('session-error type=${e.runtimeType}');
      } finally {
        final evicted = store.takeEvictionCounters();
        if (evicted.isNotEmpty) {
          _log('evicted members=${evicted.length} envelopes=${evicted.values.fold(0, (a, b) => a + b)}');
        }
      }
    } finally {
      await channel.close();
    }
  }

  (Hello, GroupLog)? _admit(SecureChannel channel, Uint8List? clientHelloBytes) {
    if (clientHelloBytes == null || clientHelloBytes.length <= _tokenLength) {
      _log('refused reason=hello-too-short');
      return null;
    }
    final token = Uint8List.sublistView(clientHelloBytes, clientHelloBytes.length - _tokenLength);
    if (!credentials.acceptsToken(token)) {
      _log('refused reason=auth-failed');
      return null;
    }
    final Hello hello;
    try {
      final helloPart = Uint8List.sublistView(clientHelloBytes, 0, clientHelloBytes.length - _tokenLength);
      final decoded = SyncCodec.decode(helloPart);
      if (decoded is! Hello) throw const MalformedMessageException('expected Hello');
      hello = decoded;
    } on Object {
      _log('refused reason=bad-hello');
      return null;
    }
    if (!GroupLog.isValidMemberId(hello.memberId)) {
      _log('refused reason=bad-member-id');
      return null;
    }
    final GroupLog store;
    try {
      store = _storeFor(_hexEncode(token));
      if (!store.checkOrPin(hello.memberId, _hexEncode(Uint8List.fromList(channel.remoteStatic)))) {
        _log('refused reason=pin-mismatch');
        return null;
      }
    } on MailboxCapExceeded {
      _log('refused reason=mailbox-cap');
      return null;
    }
    return (hello, store);
  }

  static const _tokenLength = 32;

  GroupLog _storeFor(String tokenHex) {
    final key = _groupDirName(tokenHex);
    return _stores[key] ??= GroupLog(Directory('${stateDirectory.path}/$key'), config);
  }

  static String _groupDirName(String tokenHex) => sha256.convert(utf8.encode(tokenHex)).toString().substring(0, 32);

  void _openExistingGroups() {
    for (final entry in stateDirectory.listSync().whereType<Directory>()) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      try {
        _stores[name] ??= GroupLog(entry, config);
      } on Object catch (e) {
        _log('group-unreadable type=${e.runtimeType}');
      }
    }
  }

  void _log(String line) => log?.call(line);
}

/// The store-and-forward session one client connection runs (FR-104).
final class RelaySession {
  RelaySession({
    required this.channel,
    required this.store,
    required this.memberId,
    this.config = const RelayConfig(),
  });

  final SecureChannel channel;
  final GroupLog store;
  final String memberId;
  final RelayConfig config;

  static const _batchByteBudget = SyncLimits.maxFrameBytes - 2 * 1024 * 1024;

  bool _vectorReceived = false;
  bool _vectorExchangeCompleted = false;
  int _nextBatchId = 0;
  int _ingestedBytes = 0;
  int _ingestedEnvelopes = 0;
  final Map<int, List<StoredEnvelope>> _batchesAwaitingAck = {};

  int get ingestedEnvelopes => _ingestedEnvelopes;

  Future<void> run(Hello clientHello) async {
    final relayHello = Hello(
      protocolVersion: syncProtocolVersion,
      minCompatible: minCompatibleProtocolVersion,
      appVersion: 'relay',
      memberId: 'relay',
      deviceName: 'whph-sync-relay',
      wallMs: DateTime.now().millisecondsSinceEpoch,
    );
    final answer = answerHello(local: relayHello, remote: clientHello);
    await channel.send(answer);
    if (answer is UpdateRequired) return;

    try {
      while (true) {
        final message = await channel.receive();
        switch (message) {
          case OriginRegistry():
            break;
          case VectorExchange(:final vector):
            if (_vectorReceived) throw const MalformedMessageException('second VectorExchange');
            _vectorReceived = true;
            for (final entry in vector.entries) {
              store.updateCursor(memberId, entry.key, entry.value);
            }
            await _serveLog(vector);
            _vectorExchangeCompleted = true;
          case KeyHandover():
            throw const MalformedMessageException('KeyHandover on relay leg');
          case ChangeBatchMessage():
            if (!_vectorReceived) throw const MalformedMessageException('batch before vector');
            _storeBatch(message);
          case BatchAck(:final batchId):
            _deleteAcked(batchId);
          default:
            throw MalformedMessageException('unexpected ${message.type.name}');
        }
      }
    } finally {
      // FR-110: Record completed session in a finally when vector exchange
      // finished and transport closed without protocol error.
      if (_vectorReceived && _vectorExchangeCompleted) {
        store.recordCompletedSession();
      }
    }
  }

  Future<void> _serveLog(Map<OriginId, int> clientVector) async {
    final relayVector = store.relayVector();
    await channel.send(VectorExchange(vector: relayVector, refetch: const [], heldEpochs: const []));

    final manifests = store.loadManifests();
    final origins = <OriginId>{...relayVector.keys, ...clientVector.keys};
    final allEntries = <(OriginId, StoredEnvelope, ChangeEnvelope)>[];

    for (final origin in origins) {
      final clientCursor = clientVector[origin] ?? store.floorOf(origin);
      final storedEnvelopes = store.loadEnvelopesAbove(origin, clientCursor);
      for (final stored in storedEnvelopes) {
        try {
          final envelope = ChangeEnvelope.decode(stored.frame);
          if (envelope.origin != stored.origin || envelope.originSeq != stored.fromSeq) {
            throw const MalformedMessageException('frame does not match its name');
          }
          if (envelope.node == memberId) {
            store.updateCursor(memberId, origin, envelope.originSeq);
            continue;
          }
          allEntries.add((origin, stored, envelope));
        } on Object {
          store.deleteEnvelope(stored.origin, stored.fromSeq);
        }
      }
    }

    var next = 0;
    while (next < allEntries.length) {
      final slice = <(OriginId, StoredEnvelope, ChangeEnvelope)>[];
      final sliceManifests = <OriginManifest>{};
      var bytes = 0;
      while (next < allEntries.length && slice.length < SyncLimits.maxBatchChanges) {
        final (origin, stored, envelope) = allEntries[next];
        final needed = [
          for (final m in manifests)
            if (m.origin == envelope.origin && m.coversSeq(envelope.originSeq) && !sliceManifests.contains(m)) m,
        ];
        final size = needed.fold<int>(stored.frame.length, (sum, m) => sum + _manifestSize(m));
        if (slice.isNotEmpty && bytes + size > _batchByteBudget) break;
        slice.add(allEntries[next]);
        sliceManifests.addAll(needed);
        bytes += size;
        next++;
      }
      final ranges = <OriginId, List<SeqRange>>{};
      final sliceStored = <StoredEnvelope>[];
      for (final (origin, stored, envelope) in slice) {
        ranges.putIfAbsent(origin, () => []).add(SeqRange(envelope.originSeq - 1, envelope.originSeq));
        sliceStored.add(stored);
      }
      final batchId = _nextBatchId++;
      await channel.send(ChangeBatchMessage(
        batchId: batchId,
        ranges: ranges,
        manifests: sliceManifests.toList(),
        envelopes: [for (final (_, _, envelope) in slice) envelope],
      ));
      _batchesAwaitingAck[batchId] = sliceStored;
    }
  }

  void _storeBatch(ChangeBatchMessage batch) {
    _ingestedEnvelopes += batch.envelopes.length;
    if (_ingestedEnvelopes > config.maxIngestEnvelopesPerSession) {
      throw const MalformedMessageException('per-session envelope cap exceeded');
    }
    for (final envelope in batch.envelopes) {
      final frame = envelope.encode();
      _ingestedBytes += frame.length;
      if (_ingestedBytes > config.maxIngestBytesPerSession) {
        throw const MalformedMessageException('per-session byte cap exceeded');
      }
      store.store(envelope.origin, envelope.originSeq, frame);
    }
    for (final manifest in batch.manifests) {
      final w = ByteWriter();
      manifest.writeTo(w);
      store.storeManifest(manifest.origin, manifest.fromSeq, manifest.toSeq, w.take());
    }
    store.pruneManifests();
  }

  void _deleteAcked(int batchId) {
    final slice = _batchesAwaitingAck.remove(batchId);
    if (slice == null) return;
    for (final e in slice) {
      store.updateCursor(memberId, e.origin, e.fromSeq);
    }
    store.pruneManifests();
  }

  static int _manifestSize(OriginManifest manifest) =>
      16 + 8 + 8 + 4 + manifest.hashes.length * changeHashLength + signatureLength;
}

Uint8List _hexDecode(String hex) {
  final out = BytesBuilder();
  for (var i = 0; i < hex.length; i += 2) {
    out.addByte(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out.takeBytes();
}

String _hexEncode(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
