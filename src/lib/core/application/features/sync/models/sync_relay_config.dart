import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';

/// Prefix of the peer id the relay has next to the member ids.
const String relayPeerIdPrefix = 'relay:';

/// The self-hosted relay of the group: where it is, the group token it admits
/// on, and the fingerprint of its static key that the invitation pinned. The
/// URL is kept with the token because a relay URL can carry credentials.
class SyncRelayConfig {
  static const int tokenLength = RelayEndpoint.tokenLength;
  static const int fingerprintLength = 32;

  final String url;
  final Uint8List token;
  final Uint8List fingerprint;

  /// Whether the relay's vector already made this device switch its origin and no LAN session has run since. The
  /// relay's vector is not authenticated, so a second such switch waits for a LAN session; the flag is kept with the
  /// relay so an app restart does not reset it.
  final bool restoreSwitchUsed;

  SyncRelayConfig({
    required this.url,
    required Uint8List token,
    required Uint8List fingerprint,
    this.restoreSwitchUsed = false,
  })  : token = Uint8List.fromList(token),
        fingerprint = Uint8List.fromList(fingerprint) {
    if (this.token.length != tokenLength) throw ArgumentError.value(token.length, 'token');
    if (this.fingerprint.length != fingerprintLength) throw ArgumentError.value(fingerprint.length, 'fingerprint');
  }

  /// Id of the relay as a peer: derived from the pinned fingerprint, never from the URL.
  String get peerId => '$relayPeerIdPrefix${fingerprint.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';

  static bool isRelayPeerId(String peerId) => peerId.startsWith(relayPeerIdPrefix);

  /// `host:port` of the relay, for display: the url without scheme, so no credentials a url may carry.
  String get address {
    final uri = Uri.parse(url);
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  }

  SyncRelayConfig withRestoreSwitchUsed(bool used) =>
      SyncRelayConfig(url: url, token: token, fingerprint: fingerprint, restoreSwitchUsed: used);

  RelayEndpoint toEndpoint() => RelayEndpoint(
        pinnedFingerprint: fingerprint,
        token: token,
        peerId: peerId,
        allowRestoreSwitch: !restoreSwitchUsed,
      );
}
