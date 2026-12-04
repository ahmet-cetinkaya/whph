import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';
import 'package:whph_sync_core/whph_sync_core.dart';

/// Runs one session with the relay of the group: connects, syncs, closes. An
/// unreachable relay ends as `failed(notReachable)`.
abstract interface class ISyncRelayClient {
  Future<SessionResult> sync(SyncRelayConfig relay);
}
