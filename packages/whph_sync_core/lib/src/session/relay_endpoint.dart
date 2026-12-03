import 'dart:typed_data';

/// Where and how a session reaches a self-hosted relay instead of a group
/// member. The relay is honest-but-untrusted: it is pinned by its static key
/// and gets the group token, never key material.
final class RelayEndpoint {
  RelayEndpoint({
    required Uint8List pinnedStatic,
    required Uint8List token,
    required this.peerId,
    this.maxEnvelopesPerSession = defaultMaxEnvelopesPerSession,
    this.maxBytesPerSession = defaultMaxBytesPerSession,
    this.allowRestoreSwitch = true,
  })  : pinnedStatic = Uint8List.fromList(pinnedStatic),
        token = Uint8List.fromList(token) {
    if (this.pinnedStatic.length != 32) throw ArgumentError.value(pinnedStatic.length, 'pinnedStatic');
    if (this.token.length != tokenLength) throw ArgumentError.value(token.length, 'token');
  }

  /// Length of the group token the relay admits on.
  static const tokenLength = 32;

  /// Upload budget per session, below the relay's own per-session caps
  /// (20,000 envelopes, 128 MiB). What does not fit goes in the next session:
  /// the relay's vector says where to resume.
  static const defaultMaxEnvelopesPerSession = 15000;
  static const defaultMaxBytesPerSession = 96 * 1024 * 1024;

  /// The relay's static key, from the invitation.
  final Uint8List pinnedStatic;

  /// The group token.
  final Uint8List token;

  /// Stable id of this relay as a peer of the device, derived from the pinned
  /// key (never from the URL, which can carry credentials).
  final String peerId;

  final int maxEnvelopesPerSession;
  final int maxBytesPerSession;

  /// Whether a relay vector that is ahead of this device's own origin may
  /// switch the origin. The relay's vector is not authenticated: the app turns
  /// this off after one such switch until a LAN session ran.
  final bool allowRestoreSwitch;
}
