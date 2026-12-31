import 'dart:math';

/// Most simultaneous connections the LAN server accepts.
const int lanMaxConcurrentConnections = 10;

/// Most simultaneous connections from one source address.
const int lanMaxConnectionsPerSource = 5;

/// Most of those slots for connections without a sub-protocol. Anyone on the
/// network can open one without a key, so they may not crowd out paired devices.
const int lanMaxLegacyConnections = 3;

/// Most of those from one source address; the rest stay free so that one
/// address cannot stop others from asking `device_info`.
const int lanMaxLegacyConnectionsPerSource = 2;

/// The slot of a connection whose handshake is not done yet.
class LanPendingConnection {
  final String source;
  bool _mustGiveWay = false;
  void Function()? _close;

  LanPendingConnection._(this.source);

  /// Sets how to close the connection. One that already gave way, before there
  /// was anything to close, is closed at once.
  void closeWith(void Function() close) {
    _close = close;
    if (_mustGiveWay) close();
  }

  void _giveWay() {
    _mustGiveWay = true;
    _close?.call();
  }
}

/// Connection counts of the LAN server (D7 connection limits).
class LanConnectionLimits {
  final int maxTotal;
  final int maxPerSource;
  final Map<String, int> _perSource = {};

  /// Oldest first.
  final List<LanPendingConnection> _pending = [];
  int _total = 0;
  late final LanConnectionLimits _legacy =
      LanConnectionLimits(maxTotal: lanMaxLegacyConnections, maxPerSource: lanMaxLegacyConnectionsPerSource);

  LanConnectionLimits({this.maxTotal = lanMaxConcurrentConnections, this.maxPerSource = lanMaxConnectionsPerSource});

  int get activeCount => _total;

  /// Reserves a slot for [source]; `false` when a limit is reached.
  bool tryAdmit(String source) {
    if (_total >= maxTotal || (_perSource[source] ?? 0) >= maxPerSource) return false;
    _total++;
    _perSource[source] = (_perSource[source] ?? 0) + 1;
    return true;
  }

  /// [tryAdmit] for a connection that still has to authenticate. When all slots
  /// are taken, a pending connection gives way to a source that has none
  /// pending, so that stalled handshakes cannot keep paired devices out.
  LanPendingConnection? tryAdmitPending(String source) {
    if (!tryAdmit(source) && !(_makeRoomFor(source) && tryAdmit(source))) return null;
    final connection = LanPendingConnection._(source);
    _pending.add(connection);
    return connection;
  }

  /// The handshake is done: [connection] keeps its slot until it ends.
  void keep(LanPendingConnection connection) => _pending.remove(connection);

  /// Frees what [tryAdmitPending] reserved, unless [connection] gave way.
  void releasePending(LanPendingConnection connection) {
    _pending.remove(connection);
    if (!connection._mustGiveWay) release(connection.source);
  }

  /// Closes the oldest pending connection of the source with the most of them.
  bool _makeRoomFor(String source) {
    if (_total < maxTotal || (_perSource[source] ?? 0) >= maxPerSource) return false;
    final pendingPerSource = <String, int>{};
    for (final connection in _pending) {
      pendingPerSource[connection.source] = (pendingPerSource[connection.source] ?? 0) + 1;
    }
    if (_pending.isEmpty || pendingPerSource.containsKey(source)) return false;
    final most = pendingPerSource.values.reduce(max);
    final victim = _pending.firstWhere((connection) => pendingPerSource[connection.source] == most);
    _pending.remove(victim);
    release(victim.source);
    victim._giveWay();
    return true;
  }

  /// [tryAdmit] for a connection without a sub-protocol, which also needs a place
  /// in their smaller share.
  bool tryAdmitLegacy(String source) {
    if (!_legacy.tryAdmit(source)) return false;
    if (tryAdmit(source)) return true;
    _legacy.release(source);
    return false;
  }

  /// Frees what [tryAdmitLegacy] reserved for [source].
  void releaseLegacy(String source) {
    _legacy.release(source);
    release(source);
  }

  /// Frees the slot [tryAdmit] reserved for [source].
  void release(String source) {
    final count = _perSource[source] ?? 0;
    if (count == 0) return;
    _total--;
    if (count == 1) {
      _perSource.remove(source);
    } else {
      _perSource[source] = count - 1;
    }
  }
}
