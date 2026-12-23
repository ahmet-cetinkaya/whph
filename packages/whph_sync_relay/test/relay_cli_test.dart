import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support_cli.dart';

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

  /// Starts the relay command with [flags]; the process is killed when the test ends.
  Future<Process> startRelayProcess(List<String> flags, {Map<String, String> environment = const {}}) async {
    final relay = await Process.start(
        Platform.resolvedExecutable,
        [
          'run',
          'bin/relay.dart',
          ...flags,
        ],
        environment: environment);
    addTearDown(() => relay.kill(ProcessSignal.sigkill));
    return relay;
  }

  /// Writes a key file (owner-only) and a token file with [tokenMode] into [directory]; returns the flags that name
  /// them.
  Future<List<String>> credentialFlags(Directory directory, {String tokenMode = '600'}) async {
    final keyFile = File('${directory.path}/static.key')..writeAsStringSync(_staticKeyHex);
    final tokenFile = File('${directory.path}/tokens.txt')..writeAsStringSync('$_tokenHex\n');
    await Process.run('chmod', ['600', keyFile.path]);
    await Process.run('chmod', [tokenMode, tokenFile.path]);
    return ['--static-key-file', keyFile.path, '--token-file', tokenFile.path];
  }

  /// Starts the relay command on [directory]'s state directory, with an owner-only key file and token file.
  Future<Process> launchRelay(Directory directory) async => startRelayProcess([
        '--port',
        '0',
        '--state-dir',
        '${directory.path}/state',
        ...await credentialFlags(directory),
      ]);

  /// The exit code and error output of a relay that is expected to refuse [flags]. A missing refusal must neither
  /// bind the default port nor write into the package directory.
  Future<({int code, String errors})> refusedRelay(
    Directory directory,
    List<String> flags, {
    Map<String, String> environment = const {},
  }) async =>
      refusedStart(await startRelayProcess(
        ['--port', '0', '--state-dir', '${directory.path}/state', ...flags],
        environment: environment,
      ));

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

  group('key and token sources', () {
    final skipOnWindows = Platform.isWindows ? 'needs chmod' : false;
    const timeout = Timeout(Duration(seconds: 120));

    for (final mode in ['644', '640', '604']) {
      test('a token file with mode $mode is refused with exit 77, naming the file', () async {
        final directory = await tempDirectory();
        final flags = await credentialFlags(directory, tokenMode: mode);

        final result = await refusedRelay(directory, flags);

        expect(result.code, 77);
        expect(result.errors, contains('token file ${directory.path}/tokens.txt must have 0600 permissions'));
      }, skip: skipOnWindows, timeout: timeout);
    }

    test('--static-key is an unknown argument', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);

      final result = await refusedRelay(directory, ['--static-key', _staticKeyHex, ...flags]);

      expect(result.code, 64);
      expect(result.errors, contains('unknown argument --static-key'));
      expect(result.errors, isNot(contains(_staticKeyHex)));
    }, timeout: timeout);

    test('a value glued to an unknown argument is not printed', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);

      final result = await refusedRelay(directory, ['--static-key=$_staticKeyHex', ...flags]);

      expect(result.code, 64);
      expect(result.errors, contains('unknown argument --static-key'));
      expect(result.errors, isNot(contains(_staticKeyHex)));
    }, timeout: timeout);

    test('a key given as the key file path is not printed', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);
      final tokenFlags = flags.sublist(flags.indexOf('--token-file'));

      final result = await refusedRelay(directory, ['--static-key-file', _staticKeyHex, ...tokenFlags]);

      expect(result.code, 64);
      expect(result.errors, contains('static key file not found'));
      expect(result.errors, isNot(contains(_staticKeyHex)));
    }, timeout: timeout);

    test('a token given as the token file path is not printed', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);
      final keyFlags = flags.sublist(0, flags.indexOf('--token-file'));

      final result = await refusedRelay(directory, [...keyFlags, '--token-file', _tokenHex]);

      expect(result.code, 64);
      expect(result.errors, contains('token file not found'));
      expect(result.errors, isNot(contains(_tokenHex)));
    }, skip: skipOnWindows, timeout: timeout);

    test('a bare argument is not printed', () async {
      final result = await refusedRelay(await tempDirectory(), [_staticKeyHex]);

      expect(result.code, 64);
      expect(result.errors, contains('unknown argument'));
      expect(result.errors, isNot(contains(_staticKeyHex)));
    }, timeout: timeout);

    test('a key given as a trusted proxy is not printed', () async {
      final result = await refusedRelay(await tempDirectory(), ['--trusted-proxy', _staticKeyHex]);

      expect(result.code, 64);
      expect(result.errors, contains('invalid --trusted-proxy'));
      expect(result.errors, isNot(contains(_staticKeyHex)));
    }, timeout: timeout);

    test('the environment key together with a key file is refused with exit 64', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);

      final result = await refusedRelay(directory, flags, environment: {'WHPH_RELAY_STATIC_KEY': _staticKeyHex});

      expect(result.code, 64);
      expect(result.errors, contains('WHPH_RELAY_STATIC_KEY'));
      expect(result.errors, contains('--static-key-file'));
      expect(result.errors, isNot(contains(_staticKeyHex)));
    }, skip: skipOnWindows, timeout: timeout);

    test('the start log names the key source and never the key', () async {
      for (final fromEnvironment in [false, true]) {
        final directory = await tempDirectory();
        final flags = await credentialFlags(directory);
        final tokenFlags = flags.sublist(flags.indexOf('--token-file'));
        final relay = await startRelayProcess(
          ['--port', '0', '--state-dir', '${directory.path}/state', ...(fromEnvironment ? tokenFlags : flags)],
          environment: fromEnvironment ? {'WHPH_RELAY_STATIC_KEY': _staticKeyHex} : const {},
        );
        final output = StringBuffer();
        // The fingerprint is the last start line, so the whole start log is checked once it is there.
        final startLogged = Completer<void>();
        relay.stdout.transform(utf8.decoder).listen((text) {
          output.write(text);
          if (output.toString().contains('fingerprint: ') && !startLogged.isCompleted) startLogged.complete();
        });
        unawaited(relay.stderr.drain<void>());
        await startLogged.future.timeout(const Duration(seconds: 60));

        expect(output.toString(), contains('static-key source=${fromEnvironment ? 'env' : 'file'}'));
        expect(output.toString(), isNot(contains(_staticKeyHex)));
        relay.kill(ProcessSignal.sigterm);
        await relay.exitCode.timeout(const Duration(seconds: 10));
      }
    }, skip: skipOnWindows, timeout: const Timeout(Duration(seconds: 240)));

    test('a key with a sign inside a hex pair is refused with exit 64', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);
      File(flags[1]).writeAsStringSync('+0' * 32);

      final result = await refusedRelay(directory, flags);

      expect(result.code, 64);
      expect(result.errors, contains('invalid static key'));
    }, skip: skipOnWindows, timeout: timeout);

    test('a token with a character that is not hex is refused with exit 64', () async {
      final directory = await tempDirectory();
      final flags = await credentialFlags(directory);
      File(flags[3]).writeAsStringSync('${'+0' * 32}\n');

      final result = await refusedRelay(directory, flags);

      expect(result.code, 64);
      expect(result.errors, contains('line 1'));
    }, skip: skipOnWindows, timeout: timeout);
  });
}
