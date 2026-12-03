import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_invitation.dart';
import 'package:whph/core/application/features/sync/services/sync_membership_service.dart';

/// Sets up the relay of the group from the invitation text. Fails with a [FormatException] when the text is not a
/// relay invitation.
class SetSyncRelayCommand implements IRequest<void> {
  final String invitation;

  SetSyncRelayCommand({required this.invitation});
}

class SetSyncRelayCommandHandler implements IRequestHandler<SetSyncRelayCommand, void> {
  final SyncMembershipService _membershipService;

  SetSyncRelayCommandHandler(this._membershipService);

  @override
  Future<void> call(SetSyncRelayCommand request) =>
      _membershipService.setRelay(SyncRelayInvitation.parse(request.invitation));
}
