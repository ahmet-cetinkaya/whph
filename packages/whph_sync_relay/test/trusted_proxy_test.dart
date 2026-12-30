import 'dart:io';

import 'package:test/test.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

InternetAddress _ip(String text) => InternetAddress(text);

void main() {
  group('ProxyRange', () {
    test('an IPv4 range holds the addresses under its prefix', () {
      final range = ProxyRange.parse('172.16.0.0/12');

      expect(range.contains(_ip('172.16.0.1')), isTrue);
      expect(range.contains(_ip('172.31.255.255')), isTrue);
      expect(range.contains(_ip('172.32.0.1')), isFalse);
      expect(range.contains(_ip('10.0.0.1')), isFalse);
    });

    test('a single address holds only itself', () {
      final range = ProxyRange.parse('127.0.0.1');

      expect(range.contains(_ip('127.0.0.1')), isTrue);
      expect(range.contains(_ip('127.0.0.2')), isFalse);
    });

    test('an IPv6 range holds IPv6 addresses only', () {
      final range = ProxyRange.parse('fd00::/8');

      expect(range.contains(_ip('fd12::1')), isTrue);
      expect(range.contains(_ip('fe80::1')), isFalse);
      expect(range.contains(_ip('10.0.0.1')), isFalse);
    });

    test('an IPv4-mapped IPv6 peer matches an IPv4 range', () {
      expect(ProxyRange.parse('10.0.0.0/8').contains(_ip('::ffff:10.1.2.3')), isTrue);
    });

    for (final text in ['0.0.0.0/0', '::/0', '10.0.0.0/0']) {
      test('$text is refused, because it would trust every client as a proxy', () {
        expect(
          () => ProxyRange.parse(text),
          throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('every address'))),
        );
      });
    }

    test('a range that is wide but not /0 still parses', () {
      expect(ProxyRange.parse('0.0.0.0/1').contains(_ip('1.2.3.4')), isTrue);
    });

    test('a list is comma-separated and ignores blanks', () {
      expect(ProxyRange.parseList('10.0.0.0/8, ::1,').map((range) => '$range'), ['10.0.0.0/8', '::1/128']);
    });

    for (final text in ['', 'proxy', '10.0.0.0/33', '::1/129', '10.0.0.0/-1', '10.0.0.0/8/8', '10.0.0.0/x']) {
      test('"$text" is not a range', () {
        expect(() => ProxyRange.parse(text), throwsFormatException);
      });
    }
  });

  group('clientAddressOf', () {
    final proxies = ProxyRange.parseList('127.0.0.1,10.0.0.0/8');

    test('without trusted proxies the header is never read', () {
      expect(clientAddressOf(_ip('203.0.113.9'), ['198.51.100.1'], const []), _ip('203.0.113.9'));
    });

    test('a header from an untrusted peer is ignored', () {
      expect(clientAddressOf(_ip('203.0.113.9'), ['198.51.100.1'], proxies), _ip('203.0.113.9'));
    });

    test('behind a trusted proxy the client is the forwarded address', () {
      expect(clientAddressOf(_ip('127.0.0.1'), ['198.51.100.1'], proxies), _ip('198.51.100.1'));
    });

    test('hops a client wrote itself, left of the proxy hop, are not read', () {
      expect(clientAddressOf(_ip('127.0.0.1'), ['192.0.2.66, 198.51.100.1'], proxies), _ip('198.51.100.1'));
    });

    test('trusted hops are skipped from the right, across repeated headers', () {
      expect(clientAddressOf(_ip('127.0.0.1'), ['192.0.2.66, 198.51.100.1', '10.0.0.5'], proxies), _ip('198.51.100.1'));
    });

    test('when every hop is trusted the leftmost one is the client', () {
      expect(clientAddressOf(_ip('127.0.0.1'), ['10.0.0.7, 10.0.0.5'], proxies), _ip('10.0.0.7'));
    });

    test('a missing header or a hop that is not an address falls back to the peer', () {
      expect(clientAddressOf(_ip('127.0.0.1'), null, proxies), _ip('127.0.0.1'));
      expect(clientAddressOf(_ip('127.0.0.1'), ['198.51.100.1, unknown'], proxies), _ip('127.0.0.1'));
      expect(clientAddressOf(_ip('127.0.0.1'), [' , '], proxies), _ip('127.0.0.1'));
    });
  });
}
