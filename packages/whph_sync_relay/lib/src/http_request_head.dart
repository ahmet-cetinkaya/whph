import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Most bytes of an HTTP request head, its blank line included, that the
/// relay reads before it refuses the request (FR-103 hardening).
const defaultMaxRequestHeadBytes = 8 * 1024;

/// Time a client has to send its whole request head.
const defaultRequestHeadTimeout = Duration(seconds: 2);

/// Time a refusal may take to reach a peer before its socket is destroyed.
const _responseGrace = Duration(seconds: 5);

/// Longest request line accepted; the relay serves two short paths only.
const _maxRequestLineBytes = 1024;

const _carriageReturn = 0x0D;
const _lineFeed = 0x0A;
const _horizontalTab = 0x09;
const _space = 0x20;
const _delete = 0x7F;
const _headEnd = [_carriageReturn, _lineFeed, _carriageReturn, _lineFeed];
const _supportedVersion = 'HTTP/1.1';
const _initialCapacity = 1024;

final _tokenPattern = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

/// Why a request head was not read.
enum RequestHeadFailure { tooLarge, timeout, malformed, closed, socketError }

/// The request line and header fields of one HTTP/1.1 request.
final class RequestHead {
  RequestHead({required this.method, required this.target, required Map<String, List<String>> fields})
      : _fields = fields;

  final String method;

  /// The request target as sent, in origin form (`/path?query`).
  final String target;

  /// Header fields keyed by lower-case name; a repeated field keeps every value in order.
  final Map<String, List<String>> _fields;

  String get path {
    final queryStart = target.indexOf('?');
    return queryStart < 0 ? target : target.substring(0, queryStart);
  }

  /// Every value of the field [name] (case-insensitive), or an empty list.
  List<String> values(String name) => _fields[name.toLowerCase()] ?? const [];

  /// The first value of the field [name], or null.
  String? value(String name) {
    final found = values(name);
    return found.isEmpty ? null : found.first;
  }
}

/// The outcome of reading one request head.
sealed class RequestHeadResult {
  const RequestHeadResult(this.bytesRead);

  /// Bytes taken from the connection, whatever the outcome.
  final int bytesRead;
}

final class RequestHeadReceived extends RequestHeadResult {
  const RequestHeadReceived(this.head, this.leftover, super.bytesRead);

  final RequestHead head;

  /// Bytes that arrived after the head, such as the first WebSocket frame.
  final Uint8List leftover;
}

final class RequestHeadRefused extends RequestHeadResult {
  const RequestHeadRefused(this.failure, super.bytesRead);

  final RequestHeadFailure failure;
}

/// Writes a bodiless `HTTP/1.1` [status] response (`404 Not Found`) with
/// `connection: close` on [socket], stops reading [input], and destroys the
/// socket once the response is flushed or after a grace period.
Future<void> respondAndClose(Socket socket, StreamSubscription<Uint8List>? input, String status) async {
  unawaited(input?.cancel());
  try {
    socket.add(latin1.encode('HTTP/1.1 $status\r\ncontent-length: 0\r\nconnection: close\r\n\r\n'));
    await socket.flush().timeout(_responseGrace);
  } on Object {
    // The peer is gone or not reading; the socket is destroyed either way.
  }
  socket.destroy();
}

/// Reads one request head from [input] and pauses it once the head is in,
/// so the caller can hand the same subscription on. Never holds more than
/// [maxBytes] plus one received chunk.
///
/// The caller owns the connection: on a [RequestHeadRefused] result it closes
/// it, on a [RequestHeadReceived] result it rebinds all three of [input]'s
/// handlers (data, error and done) before resuming it.
Future<RequestHeadResult> readRequestHead(
  StreamSubscription<Uint8List> input, {
  int maxBytes = defaultMaxRequestHeadBytes,
  Duration timeout = defaultRequestHeadTimeout,
}) {
  final reader = _RequestHeadReader(input, maxBytes);
  return reader.read(timeout);
}

final class _RequestHeadReader {
  _RequestHeadReader(this._input, this._maxBytes);

  final StreamSubscription<Uint8List> _input;
  final int _maxBytes;
  final _result = Completer<RequestHeadResult>();
  Uint8List _buffer = Uint8List(_initialCapacity);
  int _length = 0;
  Timer? _deadline;

  Future<RequestHeadResult> read(Duration timeout) {
    _deadline = Timer(timeout, () => _refuse(RequestHeadFailure.timeout));
    _input
      ..onData(_onData)
      ..onError((Object _) => _refuse(RequestHeadFailure.socketError))
      ..onDone(() => _refuse(RequestHeadFailure.closed));
    if (_input.isPaused) _input.resume();
    return _result.future;
  }

  void _onData(Uint8List chunk) {
    if (_result.isCompleted) return;
    final searchFrom = _length < _headEnd.length ? 0 : _length - (_headEnd.length - 1);
    _append(chunk);
    final end = _indexOfHeadEnd(searchFrom);
    if (end == null) {
      if (_length >= _maxBytes) _refuse(RequestHeadFailure.tooLarge);
      return;
    }
    final headLength = end + _headEnd.length;
    if (headLength > _maxBytes) return _refuse(RequestHeadFailure.tooLarge);
    final head = _parse(Uint8List.sublistView(_buffer, 0, end));
    if (head == null) return _refuse(RequestHeadFailure.malformed);
    _finish(
        RequestHeadReceived(head, Uint8List.fromList(Uint8List.sublistView(_buffer, headLength, _length)), _length));
  }

  void _append(Uint8List chunk) {
    final needed = _length + chunk.length;
    if (needed > _buffer.length) {
      // Doubling stops at the limit, so the buffer never holds much more than the limit plus one chunk.
      final grown = Uint8List(max(needed, min(_buffer.length * 2, _maxBytes)));
      grown.setRange(0, _length, _buffer);
      _buffer = grown;
    }
    _buffer.setRange(_length, needed, chunk);
    _length = needed;
  }

  int? _indexOfHeadEnd(int from) {
    for (var i = from; i + _headEnd.length <= _length; i++) {
      if (_buffer[i] == _carriageReturn &&
          _buffer[i + 1] == _lineFeed &&
          _buffer[i + 2] == _carriageReturn &&
          _buffer[i + 3] == _lineFeed) {
        return i;
      }
    }
    return null;
  }

  void _refuse(RequestHeadFailure failure) => _finish(RequestHeadRefused(failure, _length));

  void _finish(RequestHeadResult result) {
    if (_result.isCompleted) return;
    _deadline?.cancel();
    _input.pause();
    _buffer = Uint8List(0);
    _result.complete(result);
  }
}

/// Parses the head without its closing blank line, or returns null when it
/// breaks HTTP/1.1 syntax in any way the relay cares about.
RequestHead? _parse(Uint8List head) {
  if (!_hasOnlyCrlfLineEnds(head)) return null;
  final lines = latin1.decode(head).split('\r\n');
  final requestLine = lines.first;
  if (requestLine.length > _maxRequestLineBytes) return null;
  final parts = requestLine.split(' ');
  if (parts.length != 3) return null;
  final [method, target, version] = parts;
  if (!_tokenPattern.hasMatch(method) || !target.startsWith('/') || version != _supportedVersion) return null;
  final fields = <String, List<String>>{};
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon <= 0) return null;
    final name = line.substring(0, colon);
    if (!_tokenPattern.hasMatch(name)) return null;
    final value = _trimOptionalWhitespace(line.substring(colon + 1));
    if (value.codeUnits.any(_isControl)) return null;
    fields.putIfAbsent(name.toLowerCase(), () => []).add(value);
  }
  return RequestHead(method: method, target: target, fields: fields);
}

/// Every CR is followed by LF and every LF follows a CR.
bool _hasOnlyCrlfLineEnds(Uint8List bytes) {
  for (var i = 0; i < bytes.length; i++) {
    final byte = bytes[i];
    if (byte == _carriageReturn && (i + 1 >= bytes.length || bytes[i + 1] != _lineFeed)) return false;
    if (byte == _lineFeed && (i == 0 || bytes[i - 1] != _carriageReturn)) return false;
  }
  return true;
}

/// Control bytes other than a horizontal tab have no place in a field value.
bool _isControl(int unit) => (unit < _space && unit != _horizontalTab) || unit == _delete;

/// Strips the optional whitespace HTTP allows around a field value: spaces and tabs only.
String _trimOptionalWhitespace(String value) {
  bool isOptionalWhitespace(int unit) => unit == _space || unit == _horizontalTab;
  var start = 0;
  var end = value.length;
  while (start < end && isOptionalWhitespace(value.codeUnitAt(start))) {
    start++;
  }
  while (end > start && isOptionalWhitespace(value.codeUnitAt(end - 1))) {
    end--;
  }
  return value.substring(start, end);
}
