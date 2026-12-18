import 'dart:async';

/// Default length of one [RefusalLog] window.
const defaultRefusalLogWindow = Duration(seconds: 60);

/// Writes log lines that unauthenticated peers can cause, so that a flood of
/// them cannot flood the log (D6).
///
/// The first line of an event in a window is written at once, so an operator
/// sees each new kind of refusal immediately. Repeats are counted, and when
/// the window ends one summary line per event reports how many were
/// suppressed: `<event> suppressed=<n> window=60s`.
///
/// An event is the whole line, detail included, so a new error type is
/// written at once even while another type of the same event is suppressed.
/// Detail must therefore come from a small fixed set, never from text a peer
/// controls, or the count of tracked events could grow without bound.
final class RefusalLog {
  RefusalLog(this._write, {this.window = defaultRefusalLogWindow});

  final void Function(String line) _write;
  final Duration window;

  /// Lines written in the current window, with how many repeats were held back.
  final _suppressedByLine = <String, int>{};
  Timer? _windowEnd;

  /// Records one occurrence of [event], for example `refused reason=not-found`,
  /// with optional [detail] such as `type=SocketException`.
  void add(String event, [String? detail]) {
    final line = detail == null ? event : '$event $detail';
    final suppressed = _suppressedByLine[line];
    if (suppressed != null) {
      _suppressedByLine[line] = suppressed + 1;
      return;
    }
    _suppressedByLine[line] = 0;
    // Armed before the write, so a throwing sink cannot leave a line suppressed with no window to end it.
    _windowEnd ??= Timer(window, _endWindow);
    _write(line);
  }

  /// Writes the summaries of the current window now and stops its timer.
  void flush() {
    _windowEnd?.cancel();
    _endWindow();
  }

  void _endWindow() {
    _windowEnd = null;
    final ended = Map.of(_suppressedByLine);
    _suppressedByLine.clear();
    for (final MapEntry(key: line, value: suppressed) in ended.entries) {
      if (suppressed > 0) _write('$line suppressed=$suppressed window=${window.inSeconds}s');
    }
  }
}
