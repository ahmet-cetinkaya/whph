import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_status.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_peer_status_store.dart';
import 'package:whph/core/application/features/sync/services/sync_engine_service.dart';
import 'package:whph/core/application/features/sync/services/sync_membership_service.dart';

/// The status of the relay of the group, or `null` when none is set up.
class GetSyncRelayStatusQuery implements IRequest<SyncRelayStatus?> {}

class GetSyncRelayStatusQueryHandler implements IRequestHandler<GetSyncRelayStatusQuery, SyncRelayStatus?> {
  final SyncMembershipService _membershipService;
  final ISyncPeerStatusStore _statusStore;
  final SyncEngineService _engine;

  GetSyncRelayStatusQueryHandler(this._membershipService, this._statusStore, this._engine);

  @override
  Future<SyncRelayStatus?> call(GetSyncRelayStatusQuery request) async {
    final relay = _membershipService.relay;
    if (relay == null) return null;
    final status = await _statusStore.read(relay.peerId);
    return SyncRelayStatus(
      address: relay.address,
      lastSuccessfulSync: status?.lastSuccessLocal,
      lastResult: status?.lastResult,
      behindOnRelaySources: _engine.relayLost.length,
      newKeysPending: _engine.relayNewKeysPending,
    );
  }
}
