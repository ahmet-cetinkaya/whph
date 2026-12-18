import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_relay/src/http_request_head.dart';

const _shortTimeout = Duration(milliseconds: 200);

Uint8List _bytes(String text) => Uint8List.fromList(latin1.encode(text));

/// A request head of exactly [size] bytes, blank line included.
String _headOfSize(int size) {
  const start = 'GET /sync HTTP/1.1\r\nx-pad: ';
  const end = '\r\n\r\n';
  return '$start${'a' * (size - start.length - end.length)}$end';
}

/// Feeds [chunks] into a fresh subscription and reads one head from it; the
/// subscription must be paused once the read ends.
Future<RequestHeadResult> _read(List<String> chunks, {bool close = false, Duration timeout = _shortTimeout}) async {
  final input = StreamController<Uint8List>();
  final subscription = input.stream.listen(null);
  final pending = readRequestHead(subscription, timeout: timeout);
  for (final chunk in chunks) {
    input.add(_bytes(chunk));
  }
  if (close) unawaited(input.close());
  final result = await pending;
  // A stream that ended cannot be paused; every other outcome must leave the input paused.
  final ended = result is RequestHeadRefused && result.failure == RequestHeadFailure.closed;
  if (!ended) expect(subscription.isPaused, isTrue, reason: 'the reader pauses the input when it is done');
  return result;
}

RequestHead _headOf(RequestHeadResult result) => (result as RequestHeadReceived).head;

RequestHeadFailure _failureOf(RequestHeadResult result) => (result as RequestHeadRefused).failure;

void main() {
  test('parses the request line and the header fields', () async {
    final result =
        await _read(['GET /sync?v=1 HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Version: \t13 \r\n\r\n']);

    final head = _headOf(result);
    expect(head.method, 'GET');
    expect(head.target, '/sync?v=1');
    expect(head.path, '/sync');
    expect(head.value('upgrade'), 'websocket');
    expect(head.value('SEC-WEBSOCKET-VERSION'), '13');
    expect(head.value('missing'), isNull);
  });

  test('keeps every value of a repeated header field in order', () async {
    final result =
        await _read(['GET /sync HTTP/1.1\r\nX-Forwarded-For: 10.0.0.1\r\nx-forwarded-for: 10.0.0.2\r\n\r\n']);

    expect(_headOf(result).values('x-forwarded-for'), ['10.0.0.1', '10.0.0.2']);
  });

  test('a head split across many chunks parses the same', () async {
    final text = 'GET /health HTTP/1.1\r\nhost: relay\r\n\r\n';
    final result = await _read([for (var i = 0; i < text.length; i++) text[i]]);

    expect(_headOf(result).path, '/health');
  });

  test('returns the bytes after the head exactly', () async {
    final result = await _read(['GET /sync HTTP/1.1\r\n\r\n', 'frame-bytes']);
    final sameChunk = await _read(['GET /sync HTTP/1.1\r\n\r\nframe']);

    expect((result as RequestHeadReceived).leftover, isEmpty);
    expect(latin1.decode((sameChunk as RequestHeadReceived).leftover), 'frame');
  });

  test('a head of exactly the byte limit parses', () async {
    final result = await _read([_headOfSize(defaultMaxRequestHeadBytes)]);

    expect(_headOf(result).path, '/sync');
    expect(result.bytesRead, defaultMaxRequestHeadBytes);
  });

  test('a head one byte over the limit is refused as too large', () async {
    final result = await _read([_headOfSize(defaultMaxRequestHeadBytes + 1)]);

    expect(_failureOf(result), RequestHeadFailure.tooLarge);
  });

  test('a 1 MiB head is refused after at most the limit plus one chunk', () async {
    const chunkSize = 4096;
    final input = StreamController<Uint8List>();
    final result = readRequestHead(input.stream.listen(null), timeout: _shortTimeout);
    input.add(_bytes('GET /sync HTTP/1.1\r\nx-pad: '));
    for (var sent = 0; sent < 1024 * 1024; sent += chunkSize) {
      input.add(Uint8List(chunkSize)..fillRange(0, chunkSize, 0x61));
    }

    final refused = await result;
    expect(_failureOf(refused), RequestHeadFailure.tooLarge);
    expect(refused.bytesRead, lessThanOrEqualTo(defaultMaxRequestHeadBytes + chunkSize));
  });

  test('a finished read leaves no timer that fires later', () async {
    final result = await _read(['GET /sync HTTP/1.1\r\n\r\n']);
    await Future<void>.delayed(_shortTimeout * 2);

    expect(result, isA<RequestHeadReceived>());
  });

  test('a silent peer is refused when the timeout passes', () async {
    final result = await _read(['GET /sync HTTP/1.1\r\n']);

    expect(_failureOf(result), RequestHeadFailure.timeout);
  });

  test('a peer that closes before the head ends is refused as closed', () async {
    final result = await _read(['GET /sync HTTP/1.1\r\n'], close: true, timeout: const Duration(seconds: 5));

    expect(_failureOf(result), RequestHeadFailure.closed);
  });

  group('refuses as malformed', () {
    final cases = {
      'a bare LF inside the header block': 'GET /sync HTTP/1.1\r\nx-a: b\nx-b: c\r\n\r\n',
      'a bare CR inside a field value': 'GET /sync HTTP/1.1\r\nx-a: b\rc\r\n\r\n',
      'a control byte in a field value': 'GET /sync HTTP/1.1\r\nx-a: b\u0000c\r\n\r\n',
      'a missing version': 'GET /sync\r\n\r\n',
      'another version': 'GET /sync HTTP/1.0\r\n\r\n',
      'a target that is not a path': 'GET http://relay/sync HTTP/1.1\r\n\r\n',
      'a header line without a colon': 'GET /sync HTTP/1.1\r\nupgrade websocket\r\n\r\n',
      'a space before the colon': 'GET /sync HTTP/1.1\r\nupgrade : websocket\r\n\r\n',
      'a folded header line': 'GET /sync HTTP/1.1\r\nupgrade: web\r\n socket\r\n\r\n',
      'an over-long request line': 'GET /${'a' * 1100} HTTP/1.1\r\n\r\n',
      'an empty head': '\r\n\r\n',
    };
    for (final MapEntry(key: name, value: text) in cases.entries) {
      test(name, () async {
        expect(_failureOf(await _read([text])), RequestHeadFailure.malformed);
      });
    }
  });
}
