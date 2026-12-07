import 'dart:io';

import 'package:test/test.dart';

/// Numeric flags that are not whole numbers in range stop the relay with exit code 64 instead of
/// silently using a default.
void main() {
  Future<ProcessResult> run(List<String> flags) =>
      Process.run(Platform.resolvedExecutable, ['run', 'bin/relay.dart', ...flags]);

  const badValues = {
    '--port': ['abc', '-1', '70000'],
    '--handshake-interval-seconds': ['abc', '-1'],
    '--max-connections-per-source': ['abc', '0', '-3'],
  };

  for (final entry in badValues.entries) {
    for (final value in entry.value) {
      test('${entry.key} $value is refused with exit code 64', () async {
        final result = await run([entry.key, value]);
        expect(result.exitCode, 64);
        expect(result.stderr, contains(entry.key));
      });
    }
  }

  test('a numeric flag without a value is refused with exit code 64', () async {
    final result = await run(['--max-connections-per-source']);
    expect(result.exitCode, 64);
  });
}
