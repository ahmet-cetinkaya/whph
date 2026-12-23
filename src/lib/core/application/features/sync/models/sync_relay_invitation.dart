import 'dart:typed_data';

import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';

const String _plainInvitationScheme = 'whph-relay';
const String _tlsInvitationScheme = 'whph-relays';
const int _defaultTlsPort = 443;
const int _hexCharsPerByte = 2;
const int _hexRadix = 16;
final RegExp _hexDigitsOnly = RegExp(r'^[0-9a-fA-F]*$');

/// The text a relay operator shares: `whph-relay://<host>:<port>/<token-hex>#<fingerprint-hex>` for a relay reached
/// directly over `ws`, or `whph-relays://<host>[:<port>]/<token-hex>#<fingerprint-hex>` for a relay behind a
/// TLS-terminating proxy, reached over `wss` (port 443 when none is given). It carries the group token, so it is secret
/// like a pairing code.
class SyncRelayInvitation {
  const SyncRelayInvitation._();

  /// Reads [text] into a relay config. Throws [FormatException] when it is not a relay invitation.
  static SyncRelayConfig parse(String text) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null || uri.host.isEmpty) throw const FormatException('not a relay invitation');
    final isTls = uri.scheme == _tlsInvitationScheme;
    if (!isTls && (uri.scheme != _plainInvitationScheme || !uri.hasPort)) {
      throw const FormatException('not a relay invitation');
    }
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final port = uri.hasPort ? uri.port : _defaultTlsPort;
    final tokenHex = uri.pathSegments.length == 1 ? uri.pathSegments.single : '';
    return SyncRelayConfig(
      url: '${isTls ? 'wss' : 'ws'}://$host:$port',
      token: _bytesOfHex(tokenHex, SyncRelayConfig.tokenLength),
      fingerprint: _bytesOfHex(uri.fragment, SyncRelayConfig.fingerprintLength),
    );
  }

  static Uint8List _bytesOfHex(String hex, int length) {
    if (hex.length != length * _hexCharsPerByte) throw const FormatException('wrong length');
    // int.parse alone takes a sign, so a pair such as "+0" would pass as a zero byte.
    if (!_hexDigitsOnly.hasMatch(hex)) throw const FormatException('not hex');
    return Uint8List.fromList([
      for (var i = 0; i < hex.length; i += _hexCharsPerByte)
        int.parse(hex.substring(i, i + _hexCharsPerByte), radix: _hexRadix),
    ]);
  }
}
