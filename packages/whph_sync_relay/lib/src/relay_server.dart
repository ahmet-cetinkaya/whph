import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_core/src/model/wire_bytes.dart';

import 'mailbox_store.dart';
import 'relay_config.dart';
import 'web_socket_transport.dart';

/// The relay's WebSocket endpoint (FR-101, FR-109): one sync path plus
/// `/health`, nothing else.
///
/// Per connection the relay terminates a Noise `XX` session with its own
/// static key (the client pins the fingerprint, FR-121), authenticates the
/// group token carried beside the client's `Hello` in handshake message 3
/// (FR-103), pins member id → client static (drain defense), and then runs
/// the store-and-forward session protocol (FR-104, FR-104a): registry and
/// vector frames are answered honestly from mailbox state; `KeyHandover` is
/// refused (the relay leg never carries key material); inbound batch
/// envelopes are routed to their owner's mailbox by the envelope's `node`
/// member id (cleartext metadata, FR-120); the member's stored envelopes are
/// streamed back and deleted on ack (FR-106).
final class RelayServer {
  RelayServer({
    required this.credentials,
    required this.stateDirectory,
    this.config = const RelayConfig(),
    this.port = 8787,
    this.bindAddress,
  }) {
    stateDirectory.createSync(recursive: true);
  }

  final RelayCredentials credentials;
  final Directory stateDirectory;
  final RelayConfig config;
  final int port;
  final InternetAddress? bindAddress;

  HttpServer? _server;
  int _activeTotal = 0;
  final _perSource = <String, int>{};
  final _lastHandshakePerSource = <String, DateTime>{};
  final _memberStaticPins = <String, String>{}; // '<tokenHex>|<memberId>' → client static hex
  final _stores = <String, MailboxStore>{};

  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;

  Future<void> start() async {
    if (_server != null) return;
    final server = await HttpServer.bind(bindAddress ?? InternetAddress.anyIPv6, port);
    _server = server;
    unawaited(_serve(server));
    unawaited(_sweepLoop());
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  // --- HTTP layer ------------------------------------------------------------

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handleRequest(request));
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final source = request.connectionInfo?.remoteAddress.address ?? '';
    try {
      if (request.uri.path == '/health') {
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
        return;
      }
      if (request.uri.path != '/sync' || !WebSocketTransformer.isUpgradeRequest(request)) {
        return _refuse(request, HttpStatus.notFound);
      }
      if (!_tryAdmit(source)) return _refuse(request, HttpStatus.serviceUnavailable);
      if (!_handshakeAdmitted(source)) return _refuse(request, HttpStatus.tooManyRequests);
      try {
        final socket = await WebSocketTransformer.upgrade(
          request,
          // Noise frames do not compress; a compressed capture would hide
          // plaintext controls from analysis.
          compression: CompressionOptions.compressionOff,
        );
        await _serveSocket(socket, source);
      } on Object {
        // Upgrade failures and session errors are per-connection; the relay
        // stays up. Log discipline: ids and counts only (FR-109).
      }
    } finally {
      _release(source);
    }
  }

  void _refuse(HttpRequest request, int status) {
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

  /// Relay-tuned handshake pacing: at most one upgrade attempt per source
  /// address per [RelayConfig.minSecondsBetweenHandshakesPerSource] (advisor
  /// finding 13 — the LAN pairing limiter's thresholds would lock out
  /// members behind one NAT).
  bool _handshakeAdmitted(String source) {
    final now = DateTime.now();
    final last = _lastHandshakePerSource[source];
    if (last != null && now.difference(last).inSeconds < config.minSecondsBetweenHandshakesPerSource) {
      return false;
    }
    _lastHandshakePerSource[source] = now;
    return true;
  }

  /// Silences unused import warning; dart:collection used implicitly in runtime types.

  // dummy to suppress unused_import warning; collection used elsewhere implicitly

  // --- Per-connection session (FR-104, FR-104a) --------------------------------

  Future<void> _serveSocket(WebSocket socket, String source) async {
    final transport = RelayWebSocketTransport(
      socket,
      firstFrameTimeout: config.firstFrameTimeout,
      idleFrameTimeout: config.idleFrameTimeout,
    );
    final staticKey = await X25519KeyPair.fromPrivateKey(_hexDecode(credentials.staticKeyHex));
    SecureChannel channel;
    Uint8List? clientHelloBytes;
    try {
      (channel, clientHelloBytes) = await SecureChannel.handshake(
        transport: transport,
        initiator: false,
        staticKey: staticKey,
        // The relay accepts any client static on this leg; the client
        // authenticates the relay by pinning its static (FR-121), and the
        // relay authenticates the client by the token in the Hello payload
        // below — still before any sync traffic (FR-103).
        acceptRemoteStatic: (_) => true,
      );
    } on Object {
      await transport.close();
      return;
    }

    final clientStaticHex = _hexEncode(Uint8List.fromList(channel.remoteStatic));
    Hello clientHello;
    try {
      final decoded = SyncCodec.decode(clientHelloBytes ?? Uint8List(0));
      if (decoded is! Hello) throw const MalformedMessageException('expected Hello');
      clientHello = decoded;
    } on Object {
      await channel.close();
      await transport.close();
      return;
    }

    // Token check (FR-103): the client appends the 32-byte token to its
    // Hello payload (PR-2). `Hello` decodes its fields from the prefix; the
    // trailing 32 bytes are the token.
    if (clientHelloBytes == null || clientHelloBytes.length < 32) {
      await channel.close();
      await transport.close();
      return;
    }
    final token = Uint8List.sublistView(clientHelloBytes, clientHelloBytes.length - 32);
    if (!credentials.acceptsToken(token)) {
      await channel.close();
      await transport.close();
      return;
    }
    final tokenHex = _hexEncode(token);

    // Member-id→static pinning (drain defense): the first static that claims
    // a member id owns it until the token rotates.
    final pinKey = '$tokenHex|${clientHello.memberId}';
    final pinned = _memberStaticPins[pinKey];
    if (pinned == null) {
      _memberStaticPins[pinKey] = clientStaticHex;
    } else if (pinned != clientStaticHex) {
      await channel.close();
      await transport.close();
      return;
    }

    final store = _storeFor(tokenHex);
    if (store == null) {
      await channel.close();
      await transport.close();
      return;
    }

    final session = RelaySession(channel: channel, store: store, memberId: clientHello.memberId);
    try {
      await session.run(clientHello);
      store.recordCompletedSession();
    } on Object {
      // Session failures surface through the member's peer status.
    } finally {
      await channel.close();
      await transport.close();
    }
  }

  MailboxStore? _storeFor(String tokenHex) {
    final existing = _stores[tokenHex];
    if (existing != null) return existing;
    final dir = Directory('${stateDirectory.path}/${tokenHex.substring(0, 12)}');
    try {
      return _stores[tokenHex] = MailboxStore(dir, config);
    } on MailboxCapExceeded {
      return null;
    }
  }

  Future<void> _sweepLoop() async {
    while (_server != null) {
      await Future<void>.delayed(const Duration(hours: 6));
      for (final store in _stores.values) {
        store.sweep();
      }
    }
  }
}

/// The store-and-forward session one client connection runs (FR-104).
final class RelaySession {
  RelaySession({required this.channel, required this.store, required this.memberId});

  final SecureChannel channel;
  final MailboxStore store;
  final String memberId;

  bool _vectorReceived = false;
  int _nextBatchId = 0;
  final Map<int, List<StoredEnvelope>> _batchesAwaitingAck = {};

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

    while (true) {
      final message = await channel.receive();
      switch (message) {
        case OriginRegistry():
          // The relay keeps the origin→member routing only in memory for
          // this session; routing below uses envelope `node`, so nothing
          // persists from the registry.
          break;
        case VectorExchange():
          if (_vectorReceived) throw const MalformedMessageException('second VectorExchange');
          _vectorReceived = true;
          await _serveMailbox();
          break;
        case KeyHandover():
          // FR-104a: the relay leg never carries key material. Closing the
          // session is the safe response; a compliant client never sends it.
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
  }

  /// Streams this member's stored envelopes back as batches (FR-106) and
  /// answers the vector honestly: the relay's vector reports the exact held
  /// ranges one below their lowest seq (advisor finding 7), so the client
  /// resends precisely what is missing and nothing is fabricated.
  Future<void> _serveMailbox() async {
    final stored = store.load(memberId);
    final vector = <OriginId, int>{};
    for (final e in stored) {
      final current = vector[e.origin];
      vector[e.origin] = current == null ? e.fromSeq - 1 : (e.fromSeq - 1 < current ? e.fromSeq - 1 : current);
    }
    await channel.send(VectorExchange(vector: vector, refetch: const [], heldEpochs: const []));
    for (var i = 0; i < stored.length; i += SyncLimits.maxBatchChanges) {
      final slice = stored.skip(i).take(SyncLimits.maxBatchChanges).toList();
      final ranges = <OriginId, List<SeqRange>>{};
      for (final e in slice) {
        ranges.putIfAbsent(e.origin, () => []).add(SeqRange(e.fromSeq - 1, e.toSeq + 1));
      }
      final batchId = _nextBatchId++;
      await channel.send(ChangeBatchMessage(
        batchId: batchId,
        ranges: ranges,
        manifests: const [],
        envelopes: [for (final e in slice) ChangeEnvelope.decode(e.frame)],
      ));
      _batchesAwaitingAck[batchId] = slice;
    }
  }

  /// Routes inbound envelopes to the owner's mailbox. The envelope's `node`
  /// (author member id) is cleartext metadata (FR-120); forwarding uses it
  /// only to decide which mailbox gets the frame — the relay still cannot
  /// open the envelope. The receiving member's manifests travel with the
  /// stored frame in PR-2's client-side re-batching; the relay stores what
  /// it received.
  void _storeBatch(ChangeBatchMessage batch) {
    for (final envelope in batch.envelopes) {
      final owner = envelope.node;
      if (owner == memberId) continue; // Authored here; nothing to forward.
      final frame = _encodeEnvelope(envelope);
      store.store(owner, envelope.origin, envelope.originSeq, envelope.originSeq, frame);
    }
  }

  Uint8List _encodeEnvelope(ChangeEnvelope envelope) {
    final w = ByteWriter();
    envelope.writeTo(w);
    return w.take();
  }

  void _deleteAcked(int batchId) {
    final slice = _batchesAwaitingAck.remove(batchId);
    if (slice == null) return;
    for (final e in slice) {
      store.delete(memberId, e.origin, e.fromSeq, e.toSeq);
    }
  }
}

Uint8List _hexDecode(String hex) {
  final out = BytesBuilder();
  for (var i = 0; i < hex.length; i += 2) {
    out.addByte(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out.takeBytes();
}

String _hexEncode(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
