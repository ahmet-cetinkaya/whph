import 'package:test/test.dart';
import 'package:whph_sync_relay/src/refusal_log.dart';

void main() {
  const window = Duration(seconds: 1);
  const pastWindow = Duration(milliseconds: 1200);
  late List<String> lines;
  late RefusalLog log;

  setUp(() {
    lines = [];
    log = RefusalLog(lines.add, window: window);
  });

  tearDown(() => log.flush());

  test('the first event of a window is written at once with its detail', () {
    log.add('accept-error', 'type=SocketException');

    expect(lines, ['accept-error type=SocketException']);
  });

  test('repeats in one window become one summary line when the window ends', () async {
    for (var i = 0; i < 1000; i++) {
      log.add('refused reason=not-found');
    }
    expect(lines, ['refused reason=not-found']);

    await Future<void>.delayed(pastWindow);

    expect(lines, ['refused reason=not-found', 'refused reason=not-found suppressed=999 window=1s']);
  });

  test('each event is written at once even while another is suppressed', () {
    log
      ..add('refused reason=not-found')
      ..add('refused reason=not-found')
      ..add('refused reason=accept-rate');

    expect(lines, ['refused reason=not-found', 'refused reason=accept-rate']);
  });

  test('a new detail of a suppressed event is written at once', () {
    log
      ..add('connection-error', 'type=SocketException')
      ..add('connection-error', 'type=SocketException')
      ..add('connection-error', 'type=StateError');

    expect(lines, ['connection-error type=SocketException', 'connection-error type=StateError']);
  });

  test('an event without repeats writes no summary', () async {
    log.add('refused reason=bad-request');

    await Future<void>.delayed(pastWindow);

    expect(lines, ['refused reason=bad-request']);
  });

  test('the next window writes the first event at once again', () async {
    log
      ..add('refused reason=not-found')
      ..add('refused reason=not-found');
    await Future<void>.delayed(pastWindow);

    log.add('refused reason=not-found');

    expect(lines.last, 'refused reason=not-found');
    expect(lines, hasLength(3));
  });

  test('flush writes the pending summaries at once', () {
    log
      ..add('refused reason=evicted')
      ..add('refused reason=evicted')
      ..flush();

    expect(lines, ['refused reason=evicted', 'refused reason=evicted suppressed=1 window=1s']);
  });
}
