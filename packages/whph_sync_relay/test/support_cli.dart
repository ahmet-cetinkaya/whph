import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// How long a relay that refuses its start gets to exit.
const Duration _refusalLimit = Duration(seconds: 60);

/// The exit code and error output of a relay that is expected to refuse its start. A relay that starts instead
/// serves until it is stopped, so it is killed after [_refusalLimit] and the test fails.
Future<({int code, String errors})> refusedStart(Process relay) async {
  // Also ends the relay when the test itself times out first.
  addTearDown(() => relay.kill(ProcessSignal.sigkill));
  final errors = relay.stderr.transform(utf8.decoder).join();
  unawaited(relay.stdout.drain<void>());
  final code = await relay.exitCode.timeout(_refusalLimit, onTimeout: () {
    relay.kill(ProcessSignal.sigkill);
    fail('the relay did not refuse its start: still running after ${_refusalLimit.inSeconds} s');
  });
  return (code: code, errors: await errors);
}
