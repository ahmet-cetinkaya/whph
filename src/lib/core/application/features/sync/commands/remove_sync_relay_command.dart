import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/services/sync_engine_service.dart';

/// Removes the relay of the group; syncing over the local network goes on.
class RemoveSyncRelayCommand implements IRequest<void> {}

class RemoveSyncRelayCommandHandler implements IRequestHandler<RemoveSyncRelayCommand, void> {
  final SyncEngineService _engine;

  RemoveSyncRelayCommandHandler(this._engine);

  @override
  Future<void> call(RemoveSyncRelayCommand request) => _engine.removeRelay();
}
