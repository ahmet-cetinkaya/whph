import 'package:whph/core/application/features/sync/models/sync_result_category.dart';

/// What the relay card shows: where the relay is and how its last sessions went.
class SyncRelayStatus {
  /// `host:port` of the relay, never its token.
  final String address;
  final DateTime? lastSuccessfulSync;
  final SyncResultCategory? lastResult;

  /// How many origins the relay lost data of that this device still lacks; only a LAN session fills them.
  final int behindOnRelaySources;

  /// New epoch keys reached a member this device could not get yet: data is held until one LAN session.
  final bool newKeysPending;

  const SyncRelayStatus({
    required this.address,
    this.lastSuccessfulSync,
    this.lastResult,
    this.behindOnRelaySources = 0,
    this.newKeysPending = false,
  });
}
