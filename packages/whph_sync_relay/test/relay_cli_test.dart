import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

const _staticKeyHex = '0303030303030303030303030303030303030303030303030303030303030303';
const _tokenHex = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

/// The relay command line: numeric flags that are not whole numbers in range stop the relay with exit code 64
/// instead of silently using a default; the health check and SIGTERM end with the expected exit codes.
void main() {
  Future<ProcessResult> run(List<String> flags) =>
      Process.run(Platform.resolvedExecutable, ['run', 'bin/relay.dart', ...flags]);

  const badValues = {
    '--port': ['abc', '-1', '70000'],
    '--handshake-interval-seconds': ['abc', '-1'],
    '--max-connections-per-source': ['abc', '0', '-3'],
    '--max-connections': ['abc', '0'],
    '--max-connections-per-group': ['abc', '0'],
    '--max-pending': ['abc', '0'],
    '--max-accepts-per-source': ['abc', '0'],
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

  Future<Directory> tempDirectory() async {
    final directory = await Directory.systemTemp.createTemp('whph-relay-cli-');
    addTearDown(() => directory.delete(recursive: true));
    return directory;
  }

  test('--healthcheck exits 0 while the relay answers and 1 when nothing listens', () async {
    final directory = await tempDirectory();
    final relay = RelayServer(
      credentials: RelayCredentials(staticKeyHex: _staticKeyHex, tokens: {_tokenHex}),
      stateDirectory: Directory('${directory.path}/state'),
      port: 0,
      bindAddress: InternetAddress.loopbackIPv4,
    );
    await relay.start();
    final port = relay.boundPort!;

    final whileUp = await run(['--healthcheck', '--port', '$port']);
    await relay.stop();
    final whileDown = await run(['--healthcheck', '--port', '$port']);

    expect(whileUp.exitCode, 0);
    expect(whileDown.exitCode, 1);
  });

  /// Starts the relay command on [directory]'s state directory, with an owner-only key file and token file.
  Future<Process> launchRelay(Directory directory) async {
    final keyFile = File('${directory.path}/static.key')..writeAsStringSync(_staticKeyHex);
    final tokenFile = File('${directory.path}/tokens.txt')..writeAsStringSync('$_tokenHex\n');
    await Process.run('chmod', ['600', keyFile.path, tokenFile.path]);
    final relay = await Process.start(Platform.resolvedExecutable, [
      'run',
      'bin/relay.dart',
      '--port',
      '0',
      '--state-dir',
      '${directory.path}/state',
      '--token-file',
      tokenFile.path,
      '--static-key-file',
      keyFile.path,
    ]);
    addTearDown(() => relay.kill(ProcessSignal.sigkill));
    return relay;
  }

  /// Completes when [relay] reports that it listens, and fails with its exit code and error output when it exits
  /// first.
  Future<void> untilListening(Process relay) {
    final listening = Completer<void>();
    relay.stdout.transform(utf8.decoder).listen((text) {
      if (text.contains('listening on port') && !listening.isCompleted) listening.complete();
    });
    final errors = relay.stderr.transform(utf8.decoder).join();
    final exitedFirst = relay.exitCode.then((code) async {
      if (!listening.isCompleted) fail('relay exited with $code before it listened: ${await errors}');
    });
    return Future.any([listening.future, exitedFirst]).timeout(const Duration(seconds: 60));
  }

  test('SIGTERM stops a running relay with exit code 0', () async {
    final relay = await launchRelay(await tempDirectory());
    await untilListening(relay);

    relay.kill(ProcessSignal.sigterm);

    expect(await relay.exitCode.timeout(const Duration(seconds: 10)), 0);
  }, skip: Platform.isWindows ? 'POSIX signals only' : false, timeout: const Timeout(Duration(seconds: 90)));

  test('a second relay on the same state directory exits 75 until the first one stops', () async {
    final directory = await tempDirectory();
    final first = await launchRelay(directory);
    await untilListening(first);
    // Opening a group deletes its unfinished writes, so a refused relay must not open one.
    final unfinishedWrite = File('${directory.path}/state/${'0' * 32}/log/${'1' * 32}/00000000000000000001.env.tmp')
      ..createSync(recursive: true);

    final second = await launchRelay(directory);
    unawaited(second.stdout.drain<void>());
    final secondErrors = second.stderr.transform(utf8.decoder).join();

    expect(await second.exitCode.timeout(const Duration(seconds: 60)), 75);
    expect(await secondErrors, contains('${directory.path}/state'));
    expect(unfinishedWrite.existsSync(), isTrue);

    first.kill(ProcessSignal.sigterm);
    expect(await first.exitCode.timeout(const Duration(seconds: 10)), 0);
    await untilListening(await launchRelay(directory));
  }, skip: Platform.isWindows ? 'POSIX signals only' : false, timeout: const Timeout(Duration(seconds: 240)));

  test('a relay that stopped releases its state directory to another relay process', () async {
    final directory = await tempDirectory();
    final relay = RelayServer(
      credentials: RelayCredentials(staticKeyHex: _staticKeyHex, tokens: {_tokenHex}),
      stateDirectory: Directory('${directory.path}/state'),
      port: 0,
      bindAddress: InternetAddress.loopbackIPv4,
    );
    await relay.start();
    await relay.stop();

    await untilListening(await launchRelay(directory));
  }, skip: Platform.isWindows ? 'needs chmod' : false, timeout: const Timeout(Duration(seconds: 90)));
}
