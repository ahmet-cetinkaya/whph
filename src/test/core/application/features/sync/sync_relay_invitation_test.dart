import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_invitation.dart';

final String _token = 'ab' * 32;
final String _fingerprint = 'cd' * 32;

void main() {
  test('an invitation becomes the relay address, token and pinned fingerprint', () {
    final relay = SyncRelayInvitation.parse(' whph-relay://relay.example:8787/$_token#$_fingerprint \n');

    expect(relay.url, 'ws://relay.example:8787');
    expect(relay.address, 'relay.example:8787');
    expect(relay.token, List.filled(32, 0xab));
    expect(relay.fingerprint, List.filled(32, 0xcd));
  });

  test('an IPv6 host keeps its brackets in the url', () {
    final relay = SyncRelayInvitation.parse('whph-relay://[::1]:8787/$_token#$_fingerprint');

    expect(relay.url, 'ws://[::1]:8787');
  });

  test('a TLS invitation becomes a wss address with the given port', () {
    final relay = SyncRelayInvitation.parse('whph-relays://relay.example:8443/$_token#$_fingerprint');

    expect(relay.url, 'wss://relay.example:8443');
    expect(relay.address, 'relay.example:8443');
    expect(relay.token, List.filled(32, 0xab));
    expect(relay.fingerprint, List.filled(32, 0xcd));
  });

  test('a TLS invitation without a port uses 443', () {
    final relay = SyncRelayInvitation.parse('whph-relays://relay.example/$_token#$_fingerprint');

    expect(relay.url, 'wss://relay.example:443');
  });

  test('a TLS invitation keeps the brackets of an IPv6 host', () {
    final relay = SyncRelayInvitation.parse('whph-relays://[2001:db8::1]/$_token#$_fingerprint');

    expect(relay.url, 'wss://[2001:db8::1]:443');
  });

  for (final (name, text) in [
    ('a token with a sign in a pair', 'whph-relay://relay.example:8787/${'+0' * 32}#$_fingerprint'),
    ('a token with a minus sign in a pair', 'whph-relay://relay.example:8787/${'-0' * 32}#$_fingerprint'),
    ('a fingerprint with a sign in a pair', 'whph-relay://relay.example:8787/$_token#${'+0' * 32}'),
    ('a TLS fingerprint with a minus sign in a pair', 'whph-relays://relay.example/$_token#${'-0' * 32}'),
  ]) {
    test('$name is rejected as not hex', () {
      expect(
        () => SyncRelayInvitation.parse(text),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', 'not hex')),
      );
    });
  }

  test('an invitation with uppercase hex digits still parses', () {
    final relay = SyncRelayInvitation.parse('whph-relay://relay.example:8787/${'AB' * 32}#${'CD' * 32}');

    expect(relay.token, List.filled(32, 0xab));
    expect(relay.fingerprint, List.filled(32, 0xcd));
  });

  for (final (name, text) in [
    ('another scheme', 'https://relay.example:8787/$_token#$_fingerprint'),
    ('a wss address', 'wss://relay.example/$_token#$_fingerprint'),
    ('no port', 'whph-relay://relay.example/$_token#$_fingerprint'),
    ('no token', 'whph-relay://relay.example:8787/#$_fingerprint'),
    ('a short token', 'whph-relay://relay.example:8787/abcd#$_fingerprint'),
    ('a token that is not hex', 'whph-relay://relay.example:8787/${'zz' * 32}#$_fingerprint'),
    ('no fingerprint', 'whph-relay://relay.example:8787/$_token'),
    ('a TLS invitation without a token', 'whph-relays://relay.example/#$_fingerprint'),
    ('a TLS invitation without a fingerprint', 'whph-relays://relay.example/$_token'),
    ('a TLS invitation without a host', 'whph-relays:///$_token#$_fingerprint'),
    ('a short fingerprint', 'whph-relay://relay.example:8787/$_token#abcd'),
    ('empty text', ''),
  ]) {
    test('$name is not an invitation', () {
      expect(() => SyncRelayInvitation.parse(text), throwsFormatException);
    });
  }
}
