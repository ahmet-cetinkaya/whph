import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:whph_sync_core/whph_sync_core.dart';

import 'mailbox_store.dart';
import 'owner_only.dart';
import 'relay_config.dart';
import 'web_socket_transport.dart';

/// Receives one log line: a reason category plus counts, never tokens, keys
/// or envelope content (FR-109).
typedef RelayLogSink = void Function(String line);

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
/// envelopes and their manifests are stored for every other member of the
/// group (never back to the pusher or the author); the member's stored
/// envelopes are streamed back and deleted on ack (FR-106).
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
  final _stores = <String, MailboxStore>{};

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

  /// Runs the dormancy and idle-mailbox sweep over every group (FR-107,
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
    final source = request.connectionInfo?.remoteAddress.address ?? '';
    try {
      if (request.uri.path == '/health') {
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
        return;
      }
      if (request.uri.path != '/sync' || !WebSocketTransformer.isUpgradeRequest(request)) {
        return _refuse(request, HttpStatus.notFound, 'not-found');
      }
      // Only an admitted request holds a slot, so only it may release one.
      if (!_tryAdmit(source)) return _refuse(request, HttpStatus.serviceUnavailable, 'connection-limit');
      try {
        if (!_handshakeAdmitted(source)) return _refuse(request, HttpStatus.tooManyRequests, 'handshake-pacing');
        // No compression: Noise frames do not compress, and a compressed
        // capture would hide plaintext controls from analysis.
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
      // Upgrade failures and session errors are per-connection; the relay
      // stays up. Log discipline: categories and counts only (FR-109).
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

  /// Relay-tuned handshake pacing: at most one upgrade attempt per source
  /// address per [RelayConfig.minSecondsBetweenHandshakesPerSource] (the LAN
  /// pairing limiter's thresholds would lock out members behind one NAT).
  /// Remembered sources are bounded by [RelayConfig.maxTrackedSources].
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
        // The relay accepts any client static on this leg; the client
        // authenticates the relay by pinning its static (FR-121), and the
        // relay authenticates the client by the token in the Hello payload
        // below, still before any sync traffic (FR-103).
        acceptRemoteStatic: (_) => true,
      );
    } on Object catch (e) {
      _log('refused reason=handshake type=${e.runtimeType}');
      return;
    }

    try {
      final admitted = _admit(channel, clientHelloBytes);
      if (admitted == null) return;
      final (hello, store) = admitted;
      final session = RelaySession(channel: channel, store: store, memberId: hello.memberId, config: config);
      try {
        await session.run(hello);
        store.recordCompletedSession();
        _log('session-complete envelopes-in=${session.ingestedEnvelopes}');
      } on Object catch (e) {
        _log('session-error type=${e.runtimeType}');
      } finally {
        final evicted = store.takeEvictionCounters();
        if (evicted.isNotEmpty) {
          _log('evicted mailboxes=${evicted.length} envelopes=${evicted.values.fold(0, (a, b) => a + b)}');
        }
      }
    } finally {
      await channel.close();
    }
  }

  /// Token, member id, pinning and mailbox-cap checks, in that order, all
  /// before any sync frame. Returns null (after logging a category) to refuse.
  (Hello, MailboxStore)? _admit(SecureChannel channel, Uint8List? clientHelloBytes) {
    // The client appends the 32-byte token to its Hello payload (PR-2);
    // `Hello` decodes from the prefix, the trailing 32 bytes are the token.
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
    if (!MailboxStore.isValidMemberId(hello.memberId)) {
      _log('refused reason=bad-member-id');
      return null;
    }
    final MailboxStore store;
    try {
      store = _storeFor(_hexEncode(token));
      // Pinning (drain defense) and the mailbox cap both refuse as auth-failure.
      if (!store.checkOrPin(hello.memberId, _hexEncode(Uint8List.fromList(channel.remoteStatic)))) {
        _log('refused reason=pin-mismatch');
        return null;
      }
      store.mailboxFor(hello.memberId);
    } on MailboxCapExceeded {
      _log('refused reason=mailbox-cap');
      return null;
    }
    return (hello, store);
  }

  static const _tokenLength = 32;

  MailboxStore _storeFor(String tokenHex) {
    final key = _groupDirName(tokenHex);
    return _stores[key] ??= MailboxStore(Directory('${stateDirectory.path}/$key'), config);
  }

  /// Group directory name: a hash of the token, so no part of the secret is
  /// readable from the state directory listing.
  static String _groupDirName(String tokenHex) => sha256.convert(utf8.encode(tokenHex)).toString().substring(0, 32);

  void _openExistingGroups() {
    for (final entry in stateDirectory.listSync().whereType<Directory>()) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      try {
        _stores[name] ??= MailboxStore(entry, config);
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
  final MailboxStore store;
  final String memberId;
  final RelayConfig config;

  /// Reserve under the frame limit for the batch header and ranges.
  static const _batchByteBudget = SyncLimits.maxFrameBytes - 2 * 1024 * 1024;

  bool _vectorReceived = false;
  int _nextBatchId = 0;
  int _ingestedBytes = 0;
  int _ingestedEnvelopes = 0;
  final Map<int, List<StoredEnvelope>> _batchesAwaitingAck = {};

  /// Envelopes this session pushed so far (FR-103 per-session ingest cap).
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

    while (true) {
      final message = await channel.receive();
      switch (message) {
        case OriginRegistry():
          // Routing uses the group's mailboxes, not the registry; nothing
          // persists from it.
          break;
        case VectorExchange():
          if (_vectorReceived) throw const MalformedMessageException('second VectorExchange');
          _vectorReceived = true;
          await _serveMailbox();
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
  /// ranges one below their lowest seq, so the client resends precisely what
  /// is missing and nothing is fabricated. Each batch stays under the frame
  /// limit (envelopes and manifests counted by size) and carries the
  /// author-signed manifests that cover its envelopes (FR-105).
  Future<void> _serveMailbox() async {
    final entries = _decodableEntries();
    final vector = <OriginId, int>{};
    for (final (stored, _) in entries) {
      final current = vector[stored.origin];
      final below = stored.fromSeq - 1;
      vector[stored.origin] = current == null || below < current ? below : current;
    }
    await channel.send(VectorExchange(vector: vector, refetch: const [], heldEpochs: const []));

    final manifests = store.loadManifests(memberId);
    var next = 0;
    while (next < entries.length) {
      final slice = <(StoredEnvelope, ChangeEnvelope)>[];
      final sliceManifests = <OriginManifest>{};
      var bytes = 0;
      while (next < entries.length && slice.length < SyncLimits.maxBatchChanges) {
        final (stored, envelope) = entries[next];
        final needed = [
          for (final m in manifests)
            if (m.origin == envelope.origin && m.coversSeq(envelope.originSeq) && !sliceManifests.contains(m)) m,
        ];
        final size = needed.fold<int>(stored.frame.length, (sum, m) => sum + _manifestSize(m));
        if (slice.isNotEmpty && bytes + size > _batchByteBudget) break;
        slice.add(entries[next]);
        sliceManifests.addAll(needed);
        bytes += size;
        next++;
      }
      final ranges = <OriginId, List<SeqRange>>{};
      for (final (_, envelope) in slice) {
        ranges.putIfAbsent(envelope.origin, () => []).add(SeqRange(envelope.originSeq - 1, envelope.originSeq));
      }
      final batchId = _nextBatchId++;
      await channel.send(ChangeBatchMessage(
        batchId: batchId,
        ranges: ranges,
        manifests: sliceManifests.toList(),
        envelopes: [for (final (_, envelope) in slice) envelope],
      ));
      _batchesAwaitingAck[batchId] = [for (final (stored, _) in slice) stored];
    }
  }

  /// Stored envelopes whose frame decodes and matches its file name; any
  /// other file is deleted so one bad frame never blocks the mailbox.
  List<(StoredEnvelope, ChangeEnvelope)> _decodableEntries() {
    final entries = <(StoredEnvelope, ChangeEnvelope)>[];
    for (final stored in store.load(memberId)) {
      try {
        final envelope = ChangeEnvelope.decode(stored.frame);
        if (envelope.origin != stored.origin || envelope.originSeq != stored.fromSeq) {
          throw const MalformedMessageException('frame does not match its name');
        }
        entries.add((stored, envelope));
      } on Object {
        store.delete(memberId, stored.origin, stored.fromSeq, stored.toSeq);
      }
    }
    return entries;
  }

  /// Stores each inbound envelope and manifest for every other member of the
  /// group: not for the pusher (it has its own data) and not for the
  /// envelope's author (FR-104). The envelope's `node` is cleartext metadata
  /// (FR-120); the relay still cannot open the envelope.
  void _storeBatch(ChangeBatchMessage batch) {
    _ingestedEnvelopes += batch.envelopes.length;
    if (_ingestedEnvelopes > config.maxIngestEnvelopesPerSession) {
      throw const MalformedMessageException('per-session envelope cap exceeded');
    }
    final recipients = [
      for (final id in store.memberIds())
        if (id != memberId) id,
    ];
    for (final envelope in batch.envelopes) {
      final frame = envelope.encode();
      _ingestedBytes += frame.length;
      if (_ingestedBytes > config.maxIngestBytesPerSession) {
        throw const MalformedMessageException('per-session byte cap exceeded');
      }
      for (final recipient in recipients) {
        if (recipient == envelope.node) continue;
        store.store(recipient, envelope.origin, envelope.originSeq, envelope.originSeq, frame);
      }
    }
    for (final recipient in recipients) {
      for (final manifest in batch.manifests) {
        store.storeManifest(recipient, manifest);
      }
      store.pruneManifests(recipient);
    }
  }

  void _deleteAcked(int batchId) {
    final slice = _batchesAwaitingAck.remove(batchId);
    if (slice == null) return;
    for (final e in slice) {
      store.delete(memberId, e.origin, e.fromSeq, e.toSeq);
    }
    store.pruneManifests(memberId);
  }

  /// Wire size of [manifest]: origin, bounds, hash count, hashes, signature.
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
