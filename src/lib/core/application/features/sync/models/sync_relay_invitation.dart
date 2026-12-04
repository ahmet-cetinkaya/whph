import 'dart:typed_data';

import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';

const String _invitationScheme = 'whph-relay';
const int _hexCharsPerByte = 2;
const int _hexRadix = 16;

/// The text a relay operator shares: `whph-relay://<host>:<port>/<token-hex>#<fingerprint-hex>`.
/// It carries the group token, so it is secret like a pairing code.
class SyncRelayInvitation {
  const SyncRelayInvitation._();

  /// Reads [text] into a relay config. Throws [FormatException] when it is not a relay invitation.
  static SyncRelayConfig parse(String text) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null || uri.scheme != _invitationScheme || uri.host.isEmpty || !uri.hasPort) {
      throw const FormatException('not a relay invitation');
    }
    final tokenHex = uri.pathSegments.length == 1 ? uri.pathSegments.single : '';
    return SyncRelayConfig(
      url: 'ws://${uri.host.contains(':') ? '[${uri.host}]' : uri.host}:${uri.port}',
      token: _bytesOfHex(tokenHex, SyncRelayConfig.tokenLength),
      fingerprint: _bytesOfHex(uri.fragment, SyncRelayConfig.fingerprintLength),
    );
  }

  static Uint8List _bytesOfHex(String hex, int length) {
    if (hex.length != length * _hexCharsPerByte) throw const FormatException('wrong length');
    return Uint8List.fromList([
      for (var i = 0; i < hex.length; i += _hexCharsPerByte)
        int.parse(hex.substring(i, i + _hexCharsPerByte), radix: _hexRadix),
    ]);
  }
}
