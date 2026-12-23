// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:whph_sync_core/src/model/wire_bytes.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

import 'group_log.dart';
import 'hex.dart';
import 'http_request_head.dart';
import 'owner_only.dart';
import 'refusal_log.dart';
import 'relay_config.dart';
import 'trusted_proxy.dart';
import 'web_socket_transport.dart';

/// Receives one log line: a reason category plus counts, never tokens, keys
/// or envelope content (FR-109).
typedef RelayLogSink = void Function(String line);

const _ipv4MappedPrefix = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff];
const _ipv6Length = 16;
const _ipv4MappedLength = 12;
const _bitsPerByte = 8;

/// IPv6 prefix one source covers for the pending pool, the accept rate and
/// handshake pacing (D3). Paced by a longer prefix, one site allocation
/// could make hundreds of handshake attempts in each pacing window.
const pendingSourcePrefixBits = 48;

/// IPv6 prefix one source covers for member sessions: a common home
/// allocation, so the devices of one household share it.
const sessionSourcePrefixBits = 56;

const _acceptRateWindow = Duration(seconds: 10);

/// Kernel socket buffer size the relay asks for, per direction, while a
/// connection is pending: 64 of them then hold little kernel memory, and one
/// socket read brings little into the relay.
const pendingSocketBufferBytes = 64 * 1024;

/// The same once the group token check passed: larger, so a member uploads at
/// about this many bytes per round trip.
const sessionSocketBufferBytes = 256 * 1024;

const _linuxSendBufferOption = 7;
const _linuxReceiveBufferOption = 8;
const _bsdSendBufferOption = 0x1001;
const _bsdReceiveBufferOption = 0x1002;

/// Asks the kernel to buffer at most [bytes] in each direction of [socket]
/// (it doubles the value for its own bookkeeping). This bounds the kernel
/// memory of the socket and the size of one read from it.
void limitSocketBuffers(Socket socket, int bytes) {
  final isLinux = Platform.isLinux || Platform.isAndroid;
  for (final option in isLinux
      ? const [_linuxSendBufferOption, _linuxReceiveBufferOption]
      : const [_bsdSendBufferOption, _bsdReceiveBufferOption]) {
    socket.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelSocket, option, bytes));
  }
}

const _httpOk = '200 OK';
const _httpBadRequest = '400 Bad Request';
const _httpNotFound = '404 Not Found';
const _httpTooManyRequests = '429 Too Many Requests';
const _httpHeadTooLarge = '431 Request Header Fields Too Large';
const _httpServiceUnavailable = '503 Service Unavailable';

/// Returns the key the per-source limits count [address] against: IPv6 keyed
/// on its first [ipv6PrefixBits] bits, IPv4 and non-IP strings unchanged. The
/// relay listens on a dual-stack socket, so an IPv4 client arrives as an
/// IPv4-mapped IPv6 address (`::ffff:a.b.c.d`); it is keyed as the plain IPv4
/// address, because its prefix is all zeros and would put every IPv4 client
/// in one bucket.
String sourceKeyOf(String address, int ipv6PrefixBits) {
  final parsed = InternetAddress.tryParse(address);
  if (parsed == null || parsed.type != InternetAddressType.IPv6) return address;
  final raw = parsed.rawAddress;
  if (raw.length != _ipv6Length) return address;
  if (_hasIpv4MappedPrefix(raw)) return raw.sublist(_ipv4MappedLength).join('.');
  final prefix = Uint8List(_ipv6Length);
  final fullBytes = ipv6PrefixBits ~/ _bitsPerByte;
  prefix.setRange(0, fullBytes, raw);
  final remainingBits = ipv6PrefixBits % _bitsPerByte;
  if (remainingBits > 0) prefix[fullBytes] = raw[fullBytes] & (0xff << (_bitsPerByte - remainingBits)) & 0xff;
  return 'ipv6:${InternetAddress.fromRawAddress(prefix).address}/$ipv6PrefixBits';
}

bool _hasIpv4MappedPrefix(List<int> raw) {
  for (var i = 0; i < _ipv4MappedPrefix.length; i++) {
    if (raw[i] != _ipv4MappedPrefix[i]) return false;
  }
  return true;
}

/// Allows each source key at most [limit] events per [window], counted from
/// the first event of the window. A refused event is not counted, so a source
/// that retries is never held off for longer than one window.
final class SourceRateLimit {
  SourceRateLimit({required this.limit, required this.window, required this.maxTrackedSources});

  final int limit;
  final Duration window;

  /// Sources remembered; the least recently seen are dropped beyond this.
  final int maxTrackedSources;

  final _clock = Stopwatch()..start();
  final _windows = <String, _RateWindow>{};

  /// Counts one event of [source]; false when [source] is over its limit.
  bool tryAcquire(String source) {
    if (!allows(source)) return false;
    record(source);
    return true;
  }

  /// Whether one more event of [source] is within its limit, without
  /// counting it.
  bool allows(String source) {
    final current = _windows[source];
    return current == null || !_isOpen(current) || current.count < limit;
  }

  /// Counts one event of [source].
  void record(String source) {
    final current = _windows.remove(source);
    _windows[source] = current != null && _isOpen(current) ? (current..count += 1) : _RateWindow(_clock.elapsed);
    while (_windows.length > maxTrackedSources) {
      _windows.remove(_windows.keys.first);
    }
  }

  bool _isOpen(_RateWindow rateWindow) => _clock.elapsed - rateWindow.start < window;
}

final class _RateWindow {
  _RateWindow(this.start);

  final Duration start;
  int count = 1;
}

/// Hands out [ratePerSecond] tokens per second on average and at most
/// [burst] at once.
final class _TokenBucket {
  _TokenBucket({required this.ratePerSecond, required this.burst}) : _tokens = burst.toDouble();

  final int ratePerSecond;
  final int burst;
  final _clock = Stopwatch()..start();
  double _tokens;
  Duration _refilledAt = Duration.zero;

  bool tryTake() {
    final now = _clock.elapsed;
    final refill = (now - _refilledAt).inMicroseconds * ratePerSecond / Duration.microsecondsPerSecond;
    _tokens = min(burst.toDouble(), _tokens + refill);
    _refilledAt = now;
    if (_tokens < 1) return false;
    _tokens -= 1;
    return true;
  }
}

/// One accepted TCP connection, from accept until it ends.
final class _Connection {
  _Connection(this.socket, this.peer);

  final Socket socket;
  final InternetAddress peer;
  final age = Stopwatch()..start();

  /// The source the pending pool counts this connection against, once counted.
  String? pendingSource;

  /// Set once a handshake token was spent on this connection.
  bool handshakeStarted = false;

  bool isAborted = false;
  RelayWebSocketTransport? transport;

  /// Drops the connection at once, without a close frame.
  void abort() {
    isAborted = true;
    final upgraded = transport;
    if (upgraded == null) {
      socket.destroy();
    } else {
      upgraded.abort();
    }
  }
}

/// The relay's WebSocket endpoint (FR-101, FR-109): one sync path plus
/// `/health`, nothing else.
///
/// The relay accepts TCP itself and reads each request head with a size and
/// time cap (ADR 0001). A connection is pending until its group token check
/// passes, and only then takes a member slot: the pending pool is bounded,
/// and when it is full a new connection evicts an older one.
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

  ServerSocket? _listener;
  Completer<void> _listenerLost = Completer<void>();
  Timer? _sweepTimer;
  X25519KeyPair? _staticKey;
  final _connections = <_Connection>{};

  /// Insertion-ordered, so the first entry is the oldest.
  final _pending = <_Connection>{};
  final _pendingPerSource = <String, int>{};
  int _sessionCount = 0;
  final _sessionsPerSource = <String, int>{};
  final _sessionsPerGroup = <GroupLog, int>{};
  late final _acceptRate = SourceRateLimit(
    limit: config.maxAcceptsPerSourcePer10s,
    window: _acceptRateWindow,
    maxTrackedSources: config.maxTrackedSources,
  );
  late final _pacing = SourceRateLimit(
    limit: 1,
    window: Duration(seconds: config.minSecondsBetweenHandshakesPerSource),
    maxTrackedSources: config.maxTrackedSources,
  );
  late final _handshakeBudget = _TokenBucket(ratePerSecond: config.handshakesPerSecond, burst: config.handshakeBurst);
  final _stores = <String, GroupLog>{};
  late final _refusals = RefusalLog(_log);
  RandomAccessFile? _stateLock;

  bool get isRunning => _listener != null;
  int? get boundPort => _listener?.port;

  /// Connections that have not passed the group token check yet.
  int get pendingConnections => _pending.length;

  /// Member sessions that passed the group token check.
  int get memberSessions => _sessionCount;

  /// Completes when the listening socket closed without [stop], after a
  /// listener error. The relay then accepts nothing more, so its process
  /// should exit and be restarted.
  Future<void> get listenerLost => _listenerLost.future;

  Future<void> start() async {
    if (_listener != null) return;
    _staticKey ??= await X25519KeyPair.fromPrivateKey(hexToBytes(credentials.staticKeyHex));
    // Opening a group deletes its .tmp files, so the lock comes first.
    _stateLock ??= _lockStateDirectory();
    _openExistingGroups();
    final listener = await ServerSocket.bind(bindAddress ?? InternetAddress.anyIPv6, port);
    _listener = listener;
    if (_listenerLost.isCompleted) _listenerLost = Completer<void>();
    // A listener error closes the listener; onDone reports that, unless stop() closed it.
    listener.listen(
      _onAccept,
      onError: (Object e) => _refusals.add('accept-error', 'type=${e.runtimeType}'),
      onDone: () => _onListenerDone(listener),
    );
    sweepNow();
    _sweepTimer = Timer.periodic(const Duration(hours: 6), (_) => sweepNow());
  }

  /// Stops accepting, aborts every connection, writes the cursors not yet
  /// saved and the refusal summaries of the current window, and releases the
  /// state directory. A handshake that fails while its connection is being
  /// aborted can still log one refusal afterwards. The aborted sessions can
  /// write their member files again after this returns, so a caller that
  /// hands the directory to another process exits first, as the relay command
  /// does.
  Future<void> stop() async {
    final listener = _listener;
    _listener = null;
    _sweepTimer?.cancel();
    await listener?.close();
    for (final connection in [..._connections]) {
      connection.abort();
    }
    _flushCursors();
    _refusals.flush();
    _stateLock?.closeSync();
    _stateLock = null;
  }

  /// Runs the dormancy and idle sweep over every group (FR-107,
  /// FR-110), including groups not seen since the last restart. A group whose
  /// files cannot be written is logged and skipped, so it stops neither the
  /// other groups nor the relay.
  void sweepNow() {
    for (final store in _stores.values) {
      try {
        store.sweep();
      } on Object catch (e) {
        _log('sweep-error type=${e.runtimeType}');
      }
    }
  }

  void _flushCursors() {
    for (final store in _stores.values) {
      try {
        store.flushCursors();
      } on Object catch (e) {
        _log('flush-error type=${e.runtimeType}');
      }
    }
  }

  // --- Accept and HTTP layer ---------------------------------------------------

  void _onListenerDone(ServerSocket listener) {
    if (!identical(_listener, listener)) return;
    _log('listener-closed');
    _listener = null;
    // The process exits next, so the counts of this window are written now.
    _refusals.flush();
    _listenerLost.complete();
  }

  void _onAccept(Socket socket) {
    // Write errors surface where each write is awaited; the done future must
    // not report them again as uncaught.
    socket.done.ignore();
    final InternetAddress peer;
    try {
      peer = socket.remoteAddress;
      limitSocketBuffers(socket, pendingSocketBufferBytes);
    } on Object catch (e) {
      _refusals.add('accept-setup-error', 'type=${e.runtimeType}');
      socket.destroy();
      return;
    }
    final connection = _Connection(socket, peer);
    _connections.add(connection);
    unawaited(_serve(connection));
  }

  Future<void> _serve(_Connection connection) async {
    try {
      await _serveAccepted(connection);
    } on Object catch (e) {
      _refusals.add('connection-error', 'type=${e.runtimeType}');
      connection.abort();
    } finally {
      _connections.remove(connection);
      _leavePending(connection);
    }
  }

  /// A trusted proxy is not counted at accept: it carries many clients, and
  /// the one it forwards is known only after the head is read.
  Future<void> _serveAccepted(_Connection connection) async {
    final peerIsProxy = config.trustedProxies.any((range) => range.contains(connection.peer));
    if (!peerIsProxy) {
      final source = sourceKeyOf(connection.peer.address, pendingSourcePrefixBits);
      if (!_acceptRate.tryAcquire(source)) return _refuse(connection, null, _httpTooManyRequests, 'accept-rate');
      if (!_countPendingSource(connection, source)) {
        return _refuse(connection, null, _httpServiceUnavailable, 'pending-limit');
      }
    }
    _enterPendingPool(connection);
    final input = connection.socket.listen(null);
    final result = await readRequestHead(input);
    if (connection.isAborted) return unawaited(input.cancel());
    switch (result) {
      case RequestHeadRefused(:final failure):
        await _refuseHead(connection, input, failure);
      case RequestHeadReceived(:final head, :final leftover):
        await _route(connection, input, head, leftover, peerIsProxy: peerIsProxy);
    }
  }

  Future<void> _refuseHead(_Connection connection, StreamSubscription<Uint8List> input, RequestHeadFailure failure) {
    switch (failure) {
      case RequestHeadFailure.tooLarge:
        return _refuse(connection, input, _httpHeadTooLarge, 'head-too-large');
      case RequestHeadFailure.malformed:
        return _refuse(connection, input, _httpBadRequest, 'bad-request');
      case RequestHeadFailure.timeout:
        _logRefused('head-timeout');
        return _drop(connection, input);
      // A peer that closes early is routine and stays silent; a failed socket is not.
      case RequestHeadFailure.closed:
        return _drop(connection, input);
      case RequestHeadFailure.socketError:
        _logRefused('head-socket-error');
        return _drop(connection, input);
    }
  }

  /// Order (D4): the per-source checks, then pacing, then the global
  /// handshake budget, then the WebSocket upgrade and the Noise handshake.
  Future<void> _route(
    _Connection connection,
    StreamSubscription<Uint8List> input,
    RequestHead head,
    Uint8List leftover, {
    required bool peerIsProxy,
  }) async {
    if (head.path == '/health') return respondAndClose(connection.socket, input, _httpOk);
    if (head.path != '/sync') return _refuse(connection, input, _httpNotFound, 'not-found');
    final client = clientAddressOf(connection.peer, head.values(forwardedForHeader), config.trustedProxies);
    final source = sourceKeyOf(client.address, pendingSourcePrefixBits);
    if (peerIsProxy) {
      if (!_acceptRate.tryAcquire(source)) return _refuse(connection, input, _httpTooManyRequests, 'accept-rate');
      if (!_countPendingSource(connection, source)) {
        return _refuse(connection, input, _httpServiceUnavailable, 'pending-limit');
      }
    }
    if (!_pacing.allows(source)) return _refuse(connection, input, _httpTooManyRequests, 'handshake-pacing');
    // A refusal for the global budget does not use up the source's pacing window.
    if (!_handshakeBudget.tryTake()) return _refuse(connection, input, _httpServiceUnavailable, 'handshake-rate');
    _pacing.record(source);
    connection.handshakeStarted = true;
    final transport = await RelayWebSocketTransport.upgrade(
      connection.socket,
      input,
      leftover,
      head,
      handshakeDeadline: config.handshakeDeadline - connection.age.elapsed,
      idleFrameTimeout: config.idleFrameTimeout,
      sessionDeadline: config.sessionDeadline,
    );
    if (transport == null) return _logRefused('bad-upgrade');
    connection.transport = transport;
    if (connection.isAborted) return transport.abort();
    await _serveTransport(connection, transport, sourceKeyOf(client.address, sessionSourcePrefixBits));
  }

  Future<void> _refuse(
    _Connection connection,
    StreamSubscription<Uint8List>? input,
    String status,
    String reason,
  ) {
    _logRefused(reason);
    return respondAndClose(connection.socket, input, status);
  }

  Future<void> _drop(_Connection connection, StreamSubscription<Uint8List> input) async {
    unawaited(input.cancel());
    connection.socket.destroy();
  }

  // --- Pending pool and member slots (FR-103) ----------------------------------

  bool _countPendingSource(_Connection connection, String source) {
    if ((_pendingPerSource[source] ?? 0) >= config.maxPendingPerSource) return false;
    connection.pendingSource = source;
    _increment(_pendingPerSource, source);
    return true;
  }

  void _enterPendingPool(_Connection connection) {
    if (_pending.length >= config.maxPendingConnections) _evictPending();
    _pending.add(connection);
  }

  /// Makes room for one new connection. A connection whose handshake started
  /// is spared while any other is pending: handshakes start at a bounded rate
  /// (D13) and new connections do not, so a flood of new connections cannot
  /// cut a member's handshake short. Once started handshakes fill half the
  /// pool, the oldest connection goes, so they cannot crowd out new ones.
  void _evictPending() {
    final startedCount = _pending.where((c) => c.handshakeStarted).length;
    final victim = startedCount * 2 >= config.maxPendingConnections
        ? _pending.first
        : _pending.firstWhere((c) => !c.handshakeStarted, orElse: () => _pending.first);
    _logRefused('evicted');
    _leavePending(victim);
    victim.abort();
  }

  void _leavePending(_Connection connection) {
    if (!_pending.remove(connection)) return;
    final source = connection.pendingSource;
    if (source != null) _decrement(_pendingPerSource, source);
  }

  bool _tryStartSession(String source, GroupLog group) {
    if (_sessionCount >= config.maxConcurrentConnections) return false;
    if ((_sessionsPerSource[source] ?? 0) >= config.maxConnectionsPerSource) return false;
    if ((_sessionsPerGroup[group] ?? 0) >= config.maxConnectionsPerGroup) return false;
    _sessionCount++;
    _increment(_sessionsPerSource, source);
    _increment(_sessionsPerGroup, group);
    return true;
  }

  void _endSession(String source, GroupLog group) {
    _sessionCount--;
    _decrement(_sessionsPerSource, source);
    _decrement(_sessionsPerGroup, group);
  }

  static void _increment<K>(Map<K, int> counts, K key) => counts[key] = (counts[key] ?? 0) + 1;

  static void _decrement<K>(Map<K, int> counts, K key) {
    final count = counts[key] ?? 0;
    if (count <= 1) {
      counts.remove(key);
    } else {
      counts[key] = count - 1;
    }
  }

  // --- Per-connection session (FR-104, FR-104a) --------------------------------

  Future<void> _serveTransport(_Connection connection, RelayWebSocketTransport transport, String source) async {
    try {
      await _runSession(connection, transport, source);
    } finally {
      await transport.close();
    }
  }

  Future<void> _runSession(_Connection connection, RelayWebSocketTransport transport, String source) async {
    final SecureChannel channel;
    final Uint8List? clientHelloBytes;
    try {
      (channel, clientHelloBytes) = await SecureChannel.handshake(
        transport: transport,
        initiator: false,
        staticKey: _staticKey!,
        acceptRemoteStatic: (_) => true,
      );
    } on Object catch (e) {
      _logRefused('handshake', 'type=${e.runtimeType}');
      return;
    }

    try {
      final admitted = _admit(channel, clientHelloBytes);
      if (admitted == null) return;
      final (hello, store) = admitted;
      if (!_tryStartSession(source, store)) return await _refuseBusy(channel);
      try {
        _leavePending(connection);
        limitSocketBuffers(connection.socket, sessionSocketBufferBytes);
        transport.acknowledgeAdmission();
        await _runAdmittedSession(channel, store, hello);
      } finally {
        _endSession(source, store);
      }
    } finally {
      await channel.close();
    }
  }

  /// Tells a member that passed the token check that every slot it may use is taken, so its app tries again
  /// later. A silent close reads as a refusal of the device itself.
  Future<void> _refuseBusy(SecureChannel channel) async {
    _logRefused('connection-limit');
    try {
      await channel.send(const Busy());
    } on TransportClosedException {
      // The member left first: there is nobody to tell.
    }
  }

  Future<void> _runAdmittedSession(SecureChannel channel, GroupLog store, Hello hello) async {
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
  }

  (Hello, GroupLog)? _admit(SecureChannel channel, Uint8List? clientHelloBytes) {
    if (clientHelloBytes == null || clientHelloBytes.length <= _tokenLength) {
      _logRefused('hello-too-short');
      return null;
    }
    final token = Uint8List.sublistView(clientHelloBytes, clientHelloBytes.length - _tokenLength);
    if (!credentials.acceptsToken(token)) {
      _logRefused('auth-failed');
      return null;
    }
    final Hello hello;
    try {
      final helloPart = Uint8List.sublistView(clientHelloBytes, 0, clientHelloBytes.length - _tokenLength);
      final decoded = SyncCodec.decode(helloPart);
      if (decoded is! Hello) throw const MalformedMessageException('expected Hello');
      hello = decoded;
    } on Object {
      _logRefused('bad-hello');
      return null;
    }
    if (!GroupLog.isValidMemberId(hello.memberId)) {
      _logRefused('bad-member-id');
      return null;
    }
    final GroupLog store;
    try {
      store = _storeFor(_hexEncode(token));
      if (!store.checkOrPin(hello.memberId, _hexEncode(Uint8List.fromList(channel.remoteStatic)))) {
        _logRefused('pin-mismatch');
        return null;
      }
    } on MemberCapExceeded {
      _logRefused('member-cap');
      return null;
    }
    return (hello, store);
  }

  static const _tokenLength = 32;
  static const _stateLockFileName = '.lock';

  /// The error codes of a lock that another process holds: EAGAIN and EACCES
  /// on Linux and macOS, ERROR_LOCK_VIOLATION on Windows. Any other lock error
  /// is not a busy directory, and a restart would not fix it.
  static final _lockHeldErrorCodes = Platform.isWindows
      ? const {33}
      : Platform.isMacOS
          ? const {35, 13}
          : const {11, 13};

  GroupLog _storeFor(String tokenHex) {
    final key = _groupDirName(tokenHex);
    return _stores[key] ??= _openGroup(Directory('${stateDirectory.path}/$key'));
  }

  static String _groupDirName(String tokenHex) => sha256.convert(utf8.encode(tokenHex)).toString().substring(0, 32);

  GroupLog _openGroup(Directory directory) {
    final group = GroupLog(directory, config);
    if (group.isOverRangeCap) _log('index-over-cap');
    return group;
  }

  /// Takes the exclusive lock on the state directory, so that a second relay
  /// process stops at start instead of writing the same group files. On POSIX
  /// the lock is per process: a second relay in the same process also gets
  /// it, and closing it there releases the lock for both.
  RandomAccessFile _lockStateDirectory() {
    final lockFile = File('${stateDirectory.path}/$_stateLockFileName').openSync(mode: FileMode.append);
    try {
      lockFile.lockSync();
    } on FileSystemException catch (e) {
      lockFile.closeSync();
      if (!_lockHeldErrorCodes.contains(e.osError?.errorCode)) rethrow;
      throw StateDirectoryLocked(stateDirectory.path, e.osError);
    }
    return lockFile;
  }

  void _openExistingGroups() {
    for (final entry in stateDirectory.listSync().whereType<Directory>()) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      try {
        _stores[name] ??= _openGroup(entry);
      } on Object catch (e) {
        _log('group-unreadable type=${e.runtimeType}');
      }
    }
  }

  void _log(String line) => log?.call(line);

  /// Refusals can come from unauthenticated peers at any rate, so their lines
  /// go through the rate-limited log.
  void _logRefused(String reason, [String? detail]) => _refusals.add('refused reason=$reason', detail);
}

/// Another relay process holds the lock on the state directory.
final class StateDirectoryLocked implements Exception {
  StateDirectoryLocked(this.path, this.osError);

  final String path;
  final OSError? osError;

  @override
  String toString() =>
      'state directory $path is locked by another relay process (${osError?.message ?? 'lock failed'})';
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
  int _ingestedManifests = 0;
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
      // An envelope without a manifest, left by a batch that was cut off before manifests were written
      // first, would be refused and the member would move past it. Its author is asked for it again instead.
      if (envelope == null || (envelope.node != memberId && store.manifestsCovering(origin, seq).isEmpty)) {
        store.discardUnservable(origin, seq);
        continue;
      }
      final needed = envelope.node == memberId ? const <OriginManifest>[] : _manifestsFor(origin, seq, manifests.keys);
      final overByteBudget = bytes + frame!.length + _manifestBytes(needed) > _batchByteBudget;
      final overManifestLimit = manifests.length + needed.length > SyncLimits.maxBatchChanges;
      if (items.isNotEmpty && (overByteBudget || overManifestLimit)) {
        _carried = next;
        break;
      }
      // Only the first item of a batch gets here over the budget: it takes the
      // covers that fit, so the batch still fits one frame (D14).
      final served = overByteBudget ? _manifestsThatFit(needed, _batchByteBudget - frame.length) : needed;
      bytes += frame.length + _manifestBytes(served);
      items.add(next);
      _extendRange(ranges, origin, seq);
      if (envelope.node == memberId) continue;
      envelopes.add(envelope);
      for (final m in served) {
        manifests[(origin, m.fromSeq, m.toSeq)] = m;
      }
    }
    store.commitDiscards();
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

  /// Returns the stored manifests that cover [seq] and are not in [already].
  /// A log stored under a higher [RelayConfig.maxManifestsCoveringSeq] can hold
  /// more covers; serving at most the cap keeps every seq inside one batch's
  /// manifest limit, so a batch always makes progress.
  List<OriginManifest> _manifestsFor(OriginId origin, int seq, Iterable<(OriginId, int, int)> already) {
    final found = <OriginManifest>[];
    for (final ref in store.manifestsCovering(origin, seq)) {
      if (found.length == config.maxManifestsCoveringSeq) break;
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
  ///
  /// Every check runs before the first write, so a refused batch changes no
  /// file: a batch cut off halfway would leave stored seqs without the ranges
  /// that join them.
  void _storeBatch(ChangeBatchMessage batch) {
    final frames = [
      for (final envelope in batch.envelopes)
        (origin: envelope.origin, seq: envelope.originSeq, frame: envelope.encode()),
    ];
    // Receivers refuse an envelope without a manifest, and every client sends one with it.
    if (!batch.envelopes.every((envelope) => _isCovered(batch, envelope))) {
      throw const MalformedMessageException('envelope without a manifest');
    }
    try {
      final manifests = _newManifests(batch);
      final plan = store.planBatch(frames, batch.ranges, manifests: manifests.map(_encodedManifest).toList());
      _countIngest(frames, plan, batch.manifests, manifests);
      final dropped = store.storeBatch(plan);
      store.persistIndex();
      if (dropped > 0) log?.call('manifests-dropped count=$dropped');
    } on ArgumentError {
      throw const MalformedMessageException('sequence outside the accepted range');
    } on OriginCapExceeded {
      throw const MalformedMessageException('origin cap exceeded');
    } on RangeCapExceeded {
      throw const MalformedMessageException('range cap exceeded');
    }
  }

  bool _isCovered(ChangeBatchMessage batch, ChangeEnvelope envelope) =>
      batch.manifests.any((m) => m.origin == envelope.origin && m.coversSeq(envelope.originSeq)) ||
      store.manifestsCovering(envelope.origin, envelope.originSeq).isNotEmpty;

  /// Counts a batch toward the session's ingest caps before anything of it
  /// is written. Every pushed envelope and manifest byte counts. Only stored
  /// envelopes count toward the envelope cap, because a refused duplicate or
  /// refused re-push costs the relay no disk. Every new manifest counts
  /// toward the manifest cap, stored or dropped.
  void _countIngest(
      List<PushedFrame> frames, BatchPlan plan, List<OriginManifest> received, List<OriginManifest> newManifests) {
    _ingestedBytes += frames.fold(0, (sum, pushed) => sum + pushed.frame.length) + _manifestBytes(received);
    if (_ingestedBytes > config.maxIngestBytesPerSession) {
      throw const MalformedMessageException('per-session byte cap exceeded');
    }
    _ingestedEnvelopes += plan.storedCount;
    if (_ingestedEnvelopes > config.maxIngestEnvelopesPerSession) {
      throw const MalformedMessageException('per-session envelope cap exceeded');
    }
    _ingestedManifests += newManifests.length;
    if (_ingestedManifests > config.maxIngestManifestsPerSession) {
      throw const MalformedMessageException('per-session manifest cap exceeded');
    }
  }

  /// The manifests of [batch] that cover one of its envelopes and that the
  /// log does not hold, the first of each range only. Each costs a coverage
  /// check, so only these are counted and stored. One held here and pruned
  /// by the batch's own eviction covers no held envelope, so skipping it
  /// loses nothing.
  List<OriginManifest> _newManifests(ChangeBatchMessage batch) {
    final byRange = <(OriginId, int, int), OriginManifest>{};
    for (final manifest in batch.manifests) {
      if (!_declared(batch, manifest)) continue;
      if (store.holdsManifest(manifest.origin, manifest.fromSeq, manifest.toSeq)) continue;
      byRange.putIfAbsent((manifest.origin, manifest.fromSeq, manifest.toSeq), () => manifest);
    }
    return byRange.values.toList();
  }

  static PushedManifest _encodedManifest(OriginManifest manifest) {
    final writer = ByteWriter();
    manifest.writeTo(writer);
    return (origin: manifest.origin, from: manifest.fromSeq, to: manifest.toSeq, bytes: writer.take());
  }

  /// A manifest is kept when it covers an envelope pushed in the same batch.
  /// It may reach beyond the batch's declared ranges: an author splits its
  /// batches by size and count, but signs one manifest over a longer run.
  static bool _declared(ChangeBatchMessage batch, OriginManifest manifest) =>
      batch.envelopes.any((e) => e.origin == manifest.origin && manifest.coversSeq(e.originSeq));

  /// Total wire size of [manifests].
  static int _manifestBytes(List<OriginManifest> manifests) =>
      manifests.fold(0, (sum, manifest) => sum + _manifestSize(manifest));

  /// The leading [manifests] that fit in [room] bytes. An honest envelope
  /// always leaves room for one cover; an envelope frame larger than the
  /// budget less one manifest goes out without a cover, and the receiver
  /// refuses that envelope alone.
  static List<OriginManifest> _manifestsThatFit(List<OriginManifest> manifests, int room) {
    final fitting = <OriginManifest>[];
    var used = 0;
    for (final manifest in manifests) {
      final size = _manifestSize(manifest);
      if (used + size > room) break;
      fitting.add(manifest);
      used += size;
    }
    return fitting;
  }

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

String _hexEncode(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
