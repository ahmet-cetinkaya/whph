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
import 'trusted_proxy.dart';
import 'web_socket_transport.dart';

/// Receives one log line: a reason category plus counts, never tokens, keys
/// or envelope content (FR-109).
typedef RelayLogSink = void Function(String line);

const _ipv4MappedPrefix = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff];

/// Returns the pacing key for [addressStr]: IPv6 keyed on the /64 prefix, IPv4 and non-IP strings
/// unchanged. The relay listens on a dual-stack socket, so an IPv4 client arrives as an IPv4-mapped
/// IPv6 address (`::ffff:a.b.c.d`); it is keyed as the plain IPv4 address, because its /64 prefix is
/// all zeros and would put every IPv4 client in one bucket.
String pacingKeyOf(String addressStr) {
  final addr = InternetAddress.tryParse(addressStr);
  if (addr == null || addr.type != InternetAddressType.IPv6) return addressStr;
  final raw = addr.rawAddress;
  if (raw.length != 16) return addressStr;
  if (_hasIpv4MappedPrefix(raw)) return raw.sublist(12).join('.');
  const digits = '0123456789abcdef';
  final key = StringBuffer('ipv6:');
  for (var i = 0; i < 8; i++) {
    key.write(digits[(raw[i] >> 4) & 0xF]);
    key.write(digits[raw[i] & 0xF]);
    if (i % 2 == 1 && i < 7) key.write(':');
  }
  return key.toString();
}

bool _hasIpv4MappedPrefix(List<int> raw) {
  for (var i = 0; i < _ipv4MappedPrefix.length; i++) {
    if (raw[i] != _ipv4MappedPrefix[i]) return false;
  }
  return true;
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
    final source = _sourceOf(request);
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

  /// The key the per-source limits count [request] against: its TCP peer, or
  /// the forwarded client when the peer is a trusted proxy.
  String _sourceOf(HttpRequest request) {
    final peer = request.connectionInfo?.remoteAddress;
    if (peer == null) return '';
    final client = clientAddressOf(peer, request.headers[forwardedForHeader], config.trustedProxies);
    return pacingKeyOf(client.address);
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
      final session = RelaySession(channel: channel, store: store, memberId: hello.memberId, config: config, log: log);
      try {
        await session.run(hello);
        _log('session-complete envelopes-in=${session.ingestedEnvelopes}');
      } on TransportClosedException {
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
    } on MemberCapExceeded {
      _log('refused reason=member-cap');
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
///
/// After the vector exchange the relay sends one batch at a time and the next
/// only once the member acknowledged the previous one, so a slow reader never
/// makes the relay queue the whole log.
final class RelaySession {
  RelaySession({
    required this.channel,
    required this.store,
    required this.memberId,
    this.config = const RelayConfig(),
    this.log,
  });

  final SecureChannel channel;
  final GroupLog store;
  final String memberId;
  final RelayConfig config;
  final void Function(String line)? log;

  /// Most registrations one session may offer; a member knows at most one per origin.
  static const _maxRegistrationsPerSession = GroupLog.maxOrigins;

  static const _batchByteBudget = SyncLimits.maxFrameBytes - 2 * 1024 * 1024;

  bool _vectorReceived = false;
  bool _vectorExchangeCompleted = false;
  bool _endMarkerSent = false;
  int _registrationsOffered = 0;
  int _nextBatchId = 0;
  int _ingestedBytes = 0;
  int _ingestedEnvelopes = 0;
  int _generation = 0;

  Iterator<(OriginId, int)>? _pending;
  (OriginId, int)? _carried;
  final Map<OriginId, int> _chainEnd = {};
  _InFlightBatch? _inFlight;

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

    var closedByPeer = false;
    try {
      while (true) {
        final message = await channel.receive();
        switch (message) {
          case OriginRegistry(:final entries):
            _storeRegistrations(entries);
          case VectorExchange(:final vector):
            if (_vectorReceived) throw const MalformedMessageException('second VectorExchange');
            _vectorReceived = true;
            await _answerVector(vector);
          case KeyHandover():
            // FR-104a: the relay leg never carries key material.
            throw const MalformedMessageException('KeyHandover on relay leg');
          case ChangeBatchMessage():
            if (!_vectorReceived) throw const MalformedMessageException('batch before vector');
            _storeBatch(message);
            // The ack confirms the relay stored the batch; the client's window
            // and its end marker wait for it.
            await channel.send(BatchAck(message.batchId));
          case BatchAck(:final batchId):
            await _onAck(batchId);
          default:
            throw MalformedMessageException('unexpected ${message.type.name}');
        }
      }
    } on TransportClosedException {
      closedByPeer = true;
      rethrow;
    } finally {
      // FR-110: a session counts as completed only when the vector exchange
      // finished and the peer then closed normally, not after a protocol error.
      if (_vectorExchangeCompleted && closedByPeer) {
        store.recordCompletedSession(memberId);
      } else {
        store.flushCursors();
      }
    }
  }

  void _storeRegistrations(List<OriginRegistration> entries) {
    if (_registrationsOffered + entries.length > _maxRegistrationsPerSession) {
      throw const MalformedMessageException('per-session registration cap exceeded');
    }
    _registrationsOffered += entries.length;
    final (:added, :dropped) = store.addRegistrations(entries);
    if (dropped > 0) log?.call('registrations-dropped cap=${GroupLog.maxRegistrations} count=$dropped');
    if (added > 0) log?.call('registrations-stored count=$added');
  }

  Future<void> _answerVector(Map<OriginId, int> clientVector) async {
    for (final entry in clientVector.entries) {
      store.observeClientVector(memberId, entry.key, entry.value);
    }
    // A client in relay mode waits for one registry message before the vector.
    await channel.send(OriginRegistry(store.registrations));
    await channel.send(VectorExchange(vector: store.relayVector(), refetch: const [], heldEpochs: const []));
    final gap = store.gapFor(memberId);
    if (gap.isNotEmpty) {
      await channel.send(RelayGap({
        for (final e in gap.entries) e.key: [for (final (from, to) in e.value) SeqRange(from, to)],
      }));
    }
    _generation = store.generationOf(memberId);
    _pending = store.pendingFor(memberId, upTo: store.tops()).iterator;
    _vectorExchangeCompleted = true;
    await _sendNextBatch();
  }

  Future<void> _onAck(int batchId) async {
    final batch = _inFlight;
    // Acks are honoured in order only: an ack for anything but the batch in
    // flight must not move the cursor over data the member did not confirm.
    if (batch == null || batch.id != batchId) return;
    _inFlight = null;
    store.persistIndex();
    _acknowledge(batch.items);
    await _sendNextBatch();
  }

  void _acknowledge(List<(OriginId, int)> items) {
    final byOrigin = <OriginId, List<int>>{};
    for (final (origin, seq) in items) {
      byOrigin.putIfAbsent(origin, () => []).add(seq);
    }
    byOrigin.forEach((origin, seqs) => store.acknowledge(memberId, origin, seqs, generation: _generation));
  }

  /// Sends the next batch of stored envelopes above the member's cursor.
  /// Batches that would carry only the member's own envelopes are
  /// acknowledged without being sent.
  Future<void> _sendNextBatch() async {
    while (_inFlight == null) {
      final batch = _buildBatch();
      if (batch == null) {
        await _sendEndMarker();
        return;
      }
      if (batch.message == null) {
        _acknowledge(batch.items);
        continue;
      }
      _inFlight = batch;
      await channel.send(batch.message!);
    }
  }

  /// Tells the member nothing more follows: one empty batch, like a LAN peer's
  /// end marker. Sent once, after the last batch was acknowledged.
  Future<void> _sendEndMarker() async {
    if (_endMarkerSent) return;
    _endMarkerSent = true;
    await channel.send(ChangeBatchMessage(batchId: _nextBatchId++, ranges: const {}));
  }

  _InFlightBatch? _buildBatch() {
    final items = <(OriginId, int)>[];
    final envelopes = <ChangeEnvelope>[];
    final ranges = <OriginId, List<SeqRange>>{};
    final manifests = <(OriginId, int, int), OriginManifest>{};
    var bytes = 0;

    while (items.length < SyncLimits.maxBatchChanges) {
      final next = _takePending();
      if (next == null) break;
      final (origin, seq) = next;
      final frame = store.readEnvelope(origin, seq);
      final envelope = frame == null ? null : _decodeMatching(frame, origin, seq);
      if (envelope == null) {
        store.discardUnreadable(origin, seq);
        continue;
      }
      final needed = envelope.node == memberId ? const <OriginManifest>[] : _manifestsFor(origin, seq, manifests.keys);
      final size = frame!.length + needed.fold<int>(0, (sum, m) => sum + _manifestSize(m));
      if (items.isNotEmpty && bytes + size > _batchByteBudget) {
        _carried = next;
        break;
      }
      bytes += size;
      items.add(next);
      _extendRange(ranges, origin, seq);
      if (envelope.node == memberId) continue;
      envelopes.add(envelope);
      for (final m in needed) {
        manifests[(origin, m.fromSeq, m.toSeq)] = m;
      }
    }
    if (items.isEmpty) return null;
    if (envelopes.isEmpty) return _InFlightBatch(-1, items, null);
    final id = _nextBatchId++;
    return _InFlightBatch(
      id,
      items,
      ChangeBatchMessage(
        batchId: id,
        ranges: ranges,
        manifests: manifests.values.toList(),
        envelopes: envelopes,
      ),
    );
  }

  (OriginId, int)? _takePending() {
    final carried = _carried;
    if (carried != null) {
      _carried = null;
      return carried;
    }
    final pending = _pending;
    return pending != null && pending.moveNext() ? pending.current : null;
  }

  /// Extends the declared range of [origin] up to [seq]. The range starts at
  /// the previous served seq, so seqs the author declared absent (superseded
  /// cells) are covered, unless the relay lost data in between (FR-106).
  void _extendRange(Map<OriginId, List<SeqRange>> ranges, OriginId origin, int seq) {
    final previous = _chainEnd[origin] ?? store.cursorOf(memberId, origin);
    final from = store.hasLost(origin, previous + 1, seq - 1) ? seq - 1 : previous;
    _chainEnd[origin] = seq;
    final list = ranges.putIfAbsent(origin, () => []);
    if (list.isNotEmpty && list.last.to == from) {
      list[list.length - 1] = SeqRange(list.last.from, seq);
    } else {
      list.add(SeqRange(from, seq));
    }
  }

  ChangeEnvelope? _decodeMatching(Uint8List frame, OriginId origin, int seq) {
    try {
      final envelope = ChangeEnvelope.decode(frame);
      return envelope.origin == origin && envelope.originSeq == seq ? envelope : null;
    } on Object {
      return null;
    }
  }

  List<OriginManifest> _manifestsFor(OriginId origin, int seq, Iterable<(OriginId, int, int)> already) {
    final found = <OriginManifest>[];
    for (final ref in store.manifestsCovering(origin, seq)) {
      if (already.contains((origin, ref.from, ref.to))) continue;
      final bytes = store.readManifest(ref);
      if (bytes == null) continue;
      try {
        final reader = ByteReader(bytes);
        final manifest = OriginManifest.readFrom(reader);
        reader.expectEnd('manifest');
        found.add(manifest);
      } on Object {
        // An unreadable manifest is skipped; the author's next push replaces it.
      }
    }
    return found;
  }

  /// Stores each pushed envelope once for the whole group (FR-104), then the
  /// ranges the author declared and the manifests that fall inside them.
  void _storeBatch(ChangeBatchMessage batch) {
    try {
      for (final envelope in batch.envelopes) {
        final frame = envelope.encode();
        _ingestedBytes += frame.length;
        if (_ingestedBytes > config.maxIngestBytesPerSession) {
          throw const MalformedMessageException('per-session byte cap exceeded');
        }
        // Only stored envelopes count toward the envelope cap: a refused
        // duplicate or refused re-push costs the relay no disk.
        if (store.store(envelope.origin, envelope.originSeq, frame)) _ingestedEnvelopes++;
        if (_ingestedEnvelopes > config.maxIngestEnvelopesPerSession) {
          throw const MalformedMessageException('per-session envelope cap exceeded');
        }
      }
      _declareRanges(batch);
      for (final manifest in batch.manifests) {
        if (!_declared(batch, manifest)) continue;
        final writer = ByteWriter();
        manifest.writeTo(writer);
        store.storeManifest(manifest.origin, manifest.fromSeq, manifest.toSeq, writer.take());
      }
      store.persistIndex();
    } on ArgumentError {
      throw const MalformedMessageException('sequence outside the accepted range');
    } on OriginCapExceeded {
      throw const MalformedMessageException('origin cap exceeded');
    }
  }

  /// Records the author's declared ranges. A range counts only if it starts
  /// at or below the origin's current top (it cannot leave an undeclared hole
  /// behind it) and it is cut at the highest envelope the batch carries for
  /// that origin, so a declaration cannot claim more than the data pushed.
  void _declareRanges(ChangeBatchMessage batch) {
    final pushed = <OriginId, List<int>>{};
    for (final envelope in batch.envelopes) {
      pushed.putIfAbsent(envelope.origin, () => []).add(envelope.originSeq);
    }
    for (final entry in batch.ranges.entries) {
      final seqs = pushed[entry.key];
      if (seqs == null) continue;
      final highest = seqs.reduce((a, b) => a > b ? a : b);
      for (final range in entry.value) {
        if (range.from > store.topOf(entry.key)) continue;
        final to = range.to < highest ? range.to : highest;
        if (to > range.from) store.declareCoverage(entry.key, range.from, to, present: seqs);
      }
    }
  }

  /// A manifest is kept when it covers an envelope pushed in the same batch.
  /// It may reach beyond the batch's declared ranges: an author splits its
  /// batches by size and count, but signs one manifest over a longer run.
  static bool _declared(ChangeBatchMessage batch, OriginManifest manifest) =>
      batch.envelopes.any((e) => e.origin == manifest.origin && manifest.coversSeq(e.originSeq));

  /// Wire size of [manifest]: origin, bounds, hash count, hashes, signature.
  static int _manifestSize(OriginManifest manifest) =>
      16 + 8 + 8 + 4 + manifest.hashes.length * changeHashLength + signatureLength;
}

final class _InFlightBatch {
  const _InFlightBatch(this.id, this.items, this.message);

  final int id;

  /// Every (origin, seq) the batch accounts for, including the member's own
  /// envelopes, which are acknowledged but not sent.
  final List<(OriginId, int)> items;
  final ChangeBatchMessage? message;
}

Uint8List _hexDecode(String hex) {
  final out = BytesBuilder();
  for (var i = 0; i < hex.length; i += 2) {
    out.addByte(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out.takeBytes();
}

String _hexEncode(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
