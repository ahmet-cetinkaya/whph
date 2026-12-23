import 'dart:io';
import 'dart:typed_data';

/// The header a reverse proxy appends the client address to.
const String forwardedForHeader = 'x-forwarded-for';

const int _bitsPerByte = 8;
const int _fullByteMask = 0xff;

/// One address range in CIDR notation (`10.0.0.0/8`, `fd00::/8`), or one
/// address (`127.0.0.1`), that the relay trusts as a reverse proxy.
final class ProxyRange {
  ProxyRange._(this._network, this._prefixLength);

  /// Reads [text]. Throws [FormatException] when it is not an address or a
  /// CIDR range, or when it is a /0 range: that would let any client claim to
  /// be a proxy and choose the address the limits count it under.
  factory ProxyRange.parse(String text) {
    final parts = text.trim().split('/');
    if (parts.length > 2) throw FormatException('not an address range: $text');
    final address = InternetAddress.tryParse(parts.first);
    if (address == null) throw FormatException('not an address range: $text');
    final maxPrefix = address.rawAddress.length * _bitsPerByte;
    final prefixLength = parts.length == 2 ? int.tryParse(parts[1]) : maxPrefix;
    if (prefixLength == null || prefixLength < 0 || prefixLength > maxPrefix) {
      throw FormatException('not an address range: $text');
    }
    if (prefixLength == 0) throw FormatException('a /0 range holds every address, list the proxies themselves: $text');
    return ProxyRange._(address.rawAddress, prefixLength);
  }

  /// Reads a comma-separated list of ranges, as given to `--trusted-proxy`.
  static List<ProxyRange> parseList(String text) => [
        for (final part in text.split(','))
          if (part.trim().isNotEmpty) ProxyRange.parse(part),
      ];

  final Uint8List _network;
  final int _prefixLength;

  /// Whether [address] lies in this range. An IPv4 address mapped into IPv6
  /// (`::ffff:a.b.c.d`) matches as IPv4.
  bool contains(InternetAddress address) {
    final raw = _unmapped(address.rawAddress);
    if (raw.length != _network.length) return false;
    final fullBytes = _prefixLength ~/ _bitsPerByte;
    for (var i = 0; i < fullBytes; i++) {
      if (raw[i] != _network[i]) return false;
    }
    final remainingBits = _prefixLength % _bitsPerByte;
    if (remainingBits == 0) return true;
    final mask = (_fullByteMask << (_bitsPerByte - remainingBits)) & _fullByteMask;
    return (raw[fullBytes] & mask) == (_network[fullBytes] & mask);
  }

  @override
  String toString() => '${InternetAddress.fromRawAddress(_network).address}/$_prefixLength';
}

const int _ipv6Length = 16;
const int _mappedMarkerStart = 10;
const int _mappedPrefixLength = 12;

/// The IPv4 address inside an IPv4-mapped IPv6 address (`::ffff:a.b.c.d`), or [raw] unchanged.
Uint8List _unmapped(Uint8List raw) {
  if (raw.length != _ipv6Length) return raw;
  final isMapped = raw.take(_mappedMarkerStart).every((byte) => byte == 0) &&
      raw
          .skip(_mappedMarkerStart)
          .take(_mappedPrefixLength - _mappedMarkerStart)
          .every((byte) => byte == _fullByteMask);
  return isMapped ? Uint8List.sublistView(raw, _mappedPrefixLength) : raw;
}

/// The address the relay counts a connection against.
///
/// It is the TCP [peer] unless [peer] is in [trustedProxies]. Then it is the
/// rightmost `X-Forwarded-For` hop that is not itself a trusted proxy: each
/// trusted proxy appends the address it received the request from, so hops a
/// client wrote itself sit to the left of that one and are never read. When
/// every hop is trusted the leftmost one is used. A missing header, or a hop
/// that is not an address, falls back to [peer].
InternetAddress clientAddressOf(InternetAddress peer, List<String>? forwardedFor, List<ProxyRange> trustedProxies) {
  if (!_isTrusted(peer, trustedProxies) || forwardedFor == null) return peer;
  final hops = [
    for (final header in forwardedFor)
      for (final hop in header.split(','))
        if (hop.trim().isNotEmpty) hop.trim(),
  ];
  InternetAddress? client;
  for (final hop in hops.reversed) {
    final address = InternetAddress.tryParse(hop);
    if (address == null) return peer;
    client = address;
    if (!_isTrusted(address, trustedProxies)) return address;
  }
  return client ?? peer;
}

bool _isTrusted(InternetAddress address, List<ProxyRange> trustedProxies) =>
    trustedProxies.any((range) => range.contains(address));
