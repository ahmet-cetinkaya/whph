// Longer than the refusal limit of the helper, so a missing refusal is reported by the helper.
@Timeout(Duration(seconds: 120))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

import 'support_cli.dart';

void main() {
  late Directory tempDir;
  const tokenHex1 = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  const tokenHex2 = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
  const staticKeyHex = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('whph-relay-cli-');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  Future<({int code, String errors})> refusedRelay(List<String> flags) async => refusedStart(
        await Process.start(
            'dart', ['bin/relay.dart', '--port', '0', '--state-dir', '${tempDir.path}/state', ...flags]),
      );

  Uint8List token(String hex) =>
      Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

  test('accepts a listed token (FR-103)', () {
    final credentials = RelayCredentials(staticKeyHex: '00' * 32, tokens: {tokenHex1});
    expect(credentials.acceptsToken(token(tokenHex1)), isTrue);
  });

  test('accepts any token when multiple tokens are configured', () {
    final credentials = RelayCredentials(staticKeyHex: '00' * 32, tokens: {tokenHex1, tokenHex2});
    expect(credentials.acceptsToken(token(tokenHex1)), isTrue);
    expect(credentials.acceptsToken(token(tokenHex2)), isTrue);
    expect(
        credentials.acceptsToken(token('ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff')), isFalse);
  });

  test('rejects an unknown token before any sync traffic (FR-103)', () {
    final credentials = RelayCredentials(staticKeyHex: '00' * 32, tokens: {tokenHex1});
    expect(
        credentials.acceptsToken(token('ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff')), isFalse);
  });

  test('rejects a wrong-length token', () {
    final credentials = RelayCredentials(staticKeyHex: '00' * 32, tokens: {tokenHex1});
    expect(credentials.acceptsToken(Uint8List(31)), isFalse);
    expect(credentials.acceptsToken(Uint8List(33)), isFalse);
  });

  test('static key file with insecure permissions is rejected or handled', () async {
    if (Platform.isWindows) return;
    final keyFile = File('${tempDir.path}/insecure.key');
    keyFile.writeAsStringSync(staticKeyHex);
    Process.runSync('chmod', ['0644', keyFile.path]);

    final tokenFile = File('${tempDir.path}/tokens.txt');
    tokenFile.writeAsStringSync('$tokenHex1\n');
    Process.runSync('chmod', ['0600', tokenFile.path]);

    final result = await refusedRelay(['--static-key-file', keyFile.path, '--token-file', tokenFile.path]);

    expect(result.code, 77);
    expect(result.errors, contains('static key file ${keyFile.path} must have 0600 permissions'));
  });

  test('static key never appears in startup output or logs', () async {
    final keyFile = File('${tempDir.path}/secure.key');
    keyFile.writeAsStringSync(staticKeyHex);
    Process.runSync('chmod', ['0600', keyFile.path]);

    final tokenFile = File('${tempDir.path}/tokens.txt');
    tokenFile.writeAsStringSync('$tokenHex1\n');
    Process.runSync('chmod', ['0600', tokenFile.path]);

    final process = await Process.start(
        'dart',
        [
          'compile',
          'exe',
          'bin/relay.dart',
          '-o',
          '${tempDir.path}/relay_bin',
        ],
        workingDirectory: Directory.current.path,
        runInShell: true);
    await process.exitCode;

    final process2 = await Process.start(
        '${tempDir.path}/relay_bin',
        [
          '--static-key-file',
          keyFile.path,
          '--token-file',
          tokenFile.path,
          '--port',
          '0',
          '--state-dir',
          '${tempDir.path}/state',
        ],
        runInShell: true);

    final stdoutBuf = StringBuffer();
    final stderrBuf = StringBuffer();
    process2.stdout.transform(systemEncoding.decoder).listen(stdoutBuf.write);
    process2.stderr.transform(systemEncoding.decoder).listen(stderrBuf.write);

    await Future<void>.delayed(const Duration(milliseconds: 1500));
    process2.kill();
    await process2.exitCode;

    final output = '${stdoutBuf.toString()}\n${stderrBuf.toString()}';
    expect(output, isNot(contains(staticKeyHex)));
    expect(output, contains('fingerprint:'));
    expect(output, contains('listening on port'));
  });

  test('an unreadable key or token file is a one-line error with exit 77', () async {
    if (Platform.isWindows) return;
    final keyFile = File('${tempDir.path}/unreadable.key')..writeAsStringSync(staticKeyHex);
    final tokenFile = File('${tempDir.path}/tokens.txt')..writeAsStringSync('$tokenHex1\n');
    Future<({int code, String errors})> run() =>
        refusedRelay(['--static-key-file', keyFile.path, '--token-file', tokenFile.path]);

    Process.runSync('chmod', ['0000', keyFile.path]);
    var result = await run();
    expect(result.code, 77);
    expect(result.errors, contains('cannot read static key file'));
    expect(result.errors, isNot(contains('#0')), reason: 'no stack trace');

    Process.runSync('chmod', ['0600', keyFile.path]);
    Process.runSync('chmod', ['0000', tokenFile.path]);
    result = await run();
    expect(result.code, 77);
    expect(result.errors, contains('cannot read token file'));
    expect(result.errors, isNot(contains('#0')), reason: 'no stack trace');
  });

  test('invalid static key never leaks key characters in stderr', () async {
    const badKey = 'zz00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff';
    final keyFile = File('${tempDir.path}/bad.key');
    keyFile.writeAsStringSync(badKey);
    Process.runSync('chmod', ['0600', keyFile.path]);

    final tokenFile = File('${tempDir.path}/tokens.txt');
    tokenFile.writeAsStringSync('$tokenHex1\n');
    Process.runSync('chmod', ['0600', tokenFile.path]);

    final result = await refusedRelay(['--static-key-file', keyFile.path, '--token-file', tokenFile.path]);

    expect(result.code, 64);
    expect(result.errors, isNot(contains('zz')));
    expect(result.errors, contains('invalid static key format'));
  });

  test('hexToBytes takes pairs of hex digits and nothing else', () {
    expect(hexToBytes('00ff0A'), [0x00, 0xff, 0x0a]);
    for (final bad in ['+0', '-0', '0x', 'zz', ' 0', '0', '000']) {
      expect(() => hexToBytes(bad), throwsA(isA<FormatException>().having((e) => e.message, 'message', 'not hex')));
    }
  });

  test('a relay with a static key that is not hex does not start', () async {
    final relay = RelayServer(
      credentials: RelayCredentials(staticKeyHex: '+0' * 32, tokens: {tokenHex1}),
      stateDirectory: Directory('${tempDir.path}/state'),
      port: 0,
    );

    await expectLater(relay.start(), throwsA(isA<FormatException>()));
  });

  test('unknown argument causes immediate exit with error', () async {
    final tokenFile = File('${tempDir.path}/tokens.txt');
    tokenFile.writeAsStringSync('$tokenHex1\n');

    final result = await refusedRelay(['--bogus', '--token-file', tokenFile.path]);

    expect(result.code, 64);
    expect(result.errors, contains('unknown argument'));
  });
}
