import 'dart:typed_data';

final _hexPairs = RegExp(r'^(?:[0-9a-fA-F]{2})*$');

/// Decodes [hex], pairs of hex digits and nothing else. `int.parse` alone
/// would take `+0` and `-0` as a pair, and a key or token made of them would
/// decode to zeros.
Uint8List hexToBytes(String hex) {
  if (!_hexPairs.hasMatch(hex)) throw const FormatException('not hex');
  return Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}
