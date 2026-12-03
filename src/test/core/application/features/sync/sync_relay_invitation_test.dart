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

  for (final (name, text) in [
    ('another scheme', 'https://relay.example:8787/$_token#$_fingerprint'),
    ('no port', 'whph-relay://relay.example/$_token#$_fingerprint'),
    ('no token', 'whph-relay://relay.example:8787/#$_fingerprint'),
    ('a short token', 'whph-relay://relay.example:8787/abcd#$_fingerprint'),
    ('a token that is not hex', 'whph-relay://relay.example:8787/${'zz' * 32}#$_fingerprint'),
    ('no fingerprint', 'whph-relay://relay.example:8787/$_token'),
    ('a short fingerprint', 'whph-relay://relay.example:8787/$_token#abcd'),
    ('empty text', ''),
  ]) {
    test('$name is not an invitation', () {
      expect(() => SyncRelayInvitation.parse(text), throwsFormatException);
    });
  }
}
