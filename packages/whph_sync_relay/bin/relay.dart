import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

/// Launch: `relay --port 8787 --state-dir ./relay-state --token-file tokens.txt --static-key-file key.key`
///
/// `tokens.txt` holds one 256-bit hex token per line (one per sync group). The token file and the key file must be
/// mode 0600 or stricter (exit 77 otherwise). The key comes from `--static-key-file` or, as a fallback, from the
/// environment variable `WHPH_RELAY_STATIC_KEY`; both together stop the start (exit 64). A second relay on the
/// same `--state-dir` exits 75.
/// `--handshake-interval-seconds` (default 10; 0 turns handshake pacing off), `--max-connections-per-source`
/// (default 4), `--max-accepts-per-source` (new connections per 10 s, default 8) tune the per-address limits; they
/// count the TCP peer address, so behind a reverse proxy every device shares one address unless
/// `--trusted-proxy 172.30.0.2,::1` lists the exact addresses of the proxies (comma-separated; never a range that
/// holds other hosts, such as a Docker network or its gateway) whose `X-Forwarded-For` header names the client.
/// Without it the header is never read.
/// `--max-connections` (member sessions, default 16), `--max-connections-per-group` (default 4) and
/// `--max-pending` (connections not yet past the token check, default 64) bound the relay as a whole.
/// `WHPH_RELAY_PORT` sets the default port, which the image's health check follows.
/// `--gen-key` prints a fresh static key (run once, keep it; the invitation
/// fingerprint pins it, FR-121) and exits.
Future<void> main(List<String> args) async {
  final parsed = _parseArgs(args);
  if (exitCode != 0) return;

  if (parsed.healthcheck) {
    final port = parsed.port ?? _defaultPort();
    try {
      final client = HttpClient();
      final request = await client.get('127.0.0.1', port, '/health');
      final response = await request.close();
      await response.drain();
      client.close();
      if (response.statusCode == 200) {
        exit(0);
      } else {
        exit(1);
      }
    } on Object {
      exit(1);
    }
  }

  if (parsed.printKey) {
    final pair = await X25519KeyPair.generate();
    final privateKeyHex = bytesToHex(pair.exportPrivateKey());
    stdout.writeln('static-key: $privateKeyHex');
    stdout.writeln('fingerprint: ${bytesToHex(x25519Fingerprint(pair.publicKey))}');
    return;
  }

  String? staticKeyHex;
  final staticKeyFile = parsed.staticKeyFile;
  String sourceDesc = '';
  String keySource = '';

  final envKey = Platform.environment[_staticKeyEnvironmentVariable];
  if (envKey != null && envKey.isNotEmpty) {
    if (staticKeyFile != null) {
      stderr
          .writeln('static key given twice: set either $_staticKeyEnvironmentVariable or --static-key-file, not both');
      exitCode = 64;
      return;
    }
    staticKeyHex = envKey.trim();
    sourceDesc = '$_staticKeyEnvironmentVariable environment variable';
    keySource = 'env';
  }

  if (staticKeyHex == null && staticKeyFile != null) {
    final file = File(staticKeyFile);
    if (!file.existsSync()) {
      stderr.writeln('security error: static key file not found: ${_withoutSecrets(staticKeyFile)}');
      exitCode = 64;
      return;
    }
    if (!_isOwnerOnly(file, 'static key file')) return;
    try {
      staticKeyHex = file.readAsStringSync().trim();
    } on FileSystemException catch (e) {
      stderr.writeln('security error: cannot read static key file $staticKeyFile: ${e.osError?.message ?? e.message}');
      exitCode = 77;
      return;
    }
    sourceDesc = 'static key file $staticKeyFile';
    keySource = 'file';
  }

  if (staticKeyHex == null || staticKeyHex.isEmpty) {
    stderr.writeln(
      'missing static key: specify --static-key-file or WHPH_RELAY_STATIC_KEY env var (generate one with --gen-key)',
    );
    exitCode = 64;
    return;
  }

  // Validate static key material before listening (suppress exception text to avoid leaking key chars)
  try {
    final keyBytes = hexToBytes(staticKeyHex);
    if (keyBytes.length != 32) {
      stderr.writeln('security error: static key from $sourceDesc must be 32 bytes (64 hex chars)');
      exitCode = 64;
      return;
    }
    await X25519KeyPair.fromPrivateKey(keyBytes);
  } on Object {
    stderr.writeln('security error: invalid static key format or length from $sourceDesc');
    exitCode = 64;
    return;
  }

  final tokenFile = parsed.tokenFile;
  if (tokenFile == null) {
    stderr.writeln('missing --token-file');
    exitCode = 64;
    return;
  }
  final tokenFileObj = File(tokenFile);
  if (!tokenFileObj.existsSync()) {
    stderr.writeln('token file not found: ${_withoutSecrets(tokenFile)}');
    exitCode = 64;
    return;
  }
  if (!_isOwnerOnly(tokenFileObj, 'token file')) return;

  final tokens = <String>{};
  final List<String> lines;
  try {
    lines = tokenFileObj.readAsLinesSync();
  } on FileSystemException catch (e) {
    stderr.writeln('security error: cannot read token file $tokenFile: ${e.osError?.message ?? e.message}');
    exitCode = 77;
    return;
  }
  for (var lineNum = 1; lineNum <= lines.length; lineNum++) {
    final line = lines[lineNum - 1].trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final normalized = line.toLowerCase();
    if (normalized.length != 64 || !RegExp(r'^[0-9a-f]{64}$').hasMatch(normalized)) {
      stderr.writeln('token file error: line $lineNum must be exactly 64 lower-case hex characters');
      exitCode = 64;
      return;
    }
    tokens.add(normalized);
  }

  if (tokens.isEmpty) {
    stderr.writeln('token file has no valid tokens');
    exitCode = 64;
    return;
  }

  final relay = RelayServer(
    log: (line) => stderr.writeln('relay: $line'),
    credentials: RelayCredentials(staticKeyHex: staticKeyHex, tokens: tokens),
    stateDirectory: Directory(parsed.stateDir ?? 'relay-state'),
    port: parsed.port ?? _defaultPort(),
    config: RelayConfig(
      minSecondsBetweenHandshakesPerSource:
          parsed.handshakeIntervalSeconds ?? const RelayConfig().minSecondsBetweenHandshakesPerSource,
      maxConnectionsPerSource: parsed.maxConnectionsPerSource ?? const RelayConfig().maxConnectionsPerSource,
      maxConcurrentConnections: parsed.maxConnections ?? const RelayConfig().maxConcurrentConnections,
      maxConnectionsPerGroup: parsed.maxConnectionsPerGroup ?? const RelayConfig().maxConnectionsPerGroup,
      maxPendingConnections: parsed.maxPending ?? const RelayConfig().maxPendingConnections,
      maxAcceptsPerSourcePer10s: parsed.maxAcceptsPerSource ?? const RelayConfig().maxAcceptsPerSourcePer10s,
      trustedProxies: parsed.trustedProxies,
    ),
  );
  try {
    await relay.start();
  } on StateDirectoryLocked catch (e) {
    stderr.writeln('relay: $e');
    exitCode = _exitStateDirectoryLocked;
    return;
  }
  // A relay that lost its listener accepts nothing; exiting lets the container restart it.
  unawaited(relay.listenerLost.then((_) async {
    stderr.writeln('relay: listener closed, exiting');
    await relay.stop();
    exit(_exitListenerLost);
  }));
  // As PID 1 in a container the process ignores SIGTERM unless it handles it, and `docker stop` then waits
  // for its 10 s grace period and kills it.
  for (final signal in [if (!Platform.isWindows) ProcessSignal.sigterm, ProcessSignal.sigint]) {
    signal.watch().listen((_) async {
      await relay.stop();
      exit(0);
    });
  }
  stdout.writeln('whph-sync-relay listening on port ${relay.boundPort}');
  stdout.writeln('state directory: ${parsed.stateDir ?? 'relay-state'}');
  stdout.writeln('static-key source=$keySource');
  if (parsed.trustedProxies.isNotEmpty) stdout.writeln('trusted proxies: ${parsed.trustedProxies.join(', ')}');
  stdout.writeln(
    'fingerprint: ${bytesToHex(x25519Fingerprint((await X25519KeyPair.fromPrivateKey(hexToBytes(staticKeyHex))).publicKey))}',
  );
}

final class _Args {
  int? port;
  String? stateDir;
  String? tokenFile;
  String? staticKeyFile;
  bool printKey = false;
  bool healthcheck = false;
  int? handshakeIntervalSeconds;
  int? maxConnectionsPerSource;
  int? maxConnections;
  int? maxConnectionsPerGroup;
  int? maxPending;
  int? maxAcceptsPerSource;
  List<ProxyRange> trustedProxies = const [];
}

_Args _parseArgs(List<String> args) {
  final out = _Args();
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    switch (arg) {
      case '--port':
        final value = _intValue(args, i++, 0, 65535);
        if (value == null) return out;
        out.port = value;
      case '--state-dir':
        if (i + 1 >= args.length) {
          stderr.writeln('missing value for --state-dir');
          exitCode = 64;
          return out;
        }
        out.stateDir = args[++i];
      case '--token-file':
        if (i + 1 >= args.length) {
          stderr.writeln('missing value for --token-file');
          exitCode = 64;
          return out;
        }
        out.tokenFile = args[++i];
      case '--static-key-file':
        if (i + 1 >= args.length) {
          stderr.writeln('missing value for --static-key-file');
          exitCode = 64;
          return out;
        }
        out.staticKeyFile = args[++i];
      case '--gen-key':
        out.printKey = true;
      case '--healthcheck':
        out.healthcheck = true;
      case '--handshake-interval-seconds':
        final value = _intValue(args, i++, 0, null);
        if (value == null) return out;
        out.handshakeIntervalSeconds = value;
      case '--max-connections-per-source':
        final value = _intValue(args, i++, 1, null);
        if (value == null) return out;
        out.maxConnectionsPerSource = value;
      case '--max-connections':
        final value = _intValue(args, i++, 1, null);
        if (value == null) return out;
        out.maxConnections = value;
      case '--max-connections-per-group':
        final value = _intValue(args, i++, 1, null);
        if (value == null) return out;
        out.maxConnectionsPerGroup = value;
      case '--max-pending':
        final value = _intValue(args, i++, 1, null);
        if (value == null) return out;
        out.maxPending = value;
      case '--max-accepts-per-source':
        final value = _intValue(args, i++, 1, null);
        if (value == null) return out;
        out.maxAcceptsPerSource = value;
      case '--trusted-proxy':
        if (i + 1 >= args.length) {
          stderr.writeln('missing value for --trusted-proxy');
          exitCode = 64;
          return out;
        }
        try {
          out.trustedProxies = ProxyRange.parseList(args[++i]);
        } on FormatException catch (e) {
          stderr.writeln('invalid --trusted-proxy: ${_withoutSecrets(e.message)}');
          exitCode = 64;
          return out;
        }
      default:
        stderr.writeln('unknown argument ${_printableArgument(arg)}');
        exitCode = 64;
        return out;
    }
  }
  return out;
}

/// Half a key or more. A shorter run can be part of a path.
final RegExp _longHexRun = RegExp(r'[0-9a-fA-F]{32,}');

/// [text] with every run of hex digits long enough to be a key or token hidden, so that a secret given in the wrong
/// place does not reach the log.
String _withoutSecrets(String text) => text.replaceAll(_longHexRun, '<hidden hex value>');

/// What the log may show of an argument the relay does not know. A bare value, or one glued to a flag name with `=`,
/// can be a secret, such as after the removed `--static-key`, so only a flag name is shown.
String _printableArgument(String argument) {
  if (!argument.startsWith('--')) return '(not printed: it does not start with --)';
  return _withoutSecrets(argument.split('=').first);
}

const int _defaultRelayPort = 8787;

const String _staticKeyEnvironmentVariable = 'WHPH_RELAY_STATIC_KEY';

const int _permissionBits = 0x1FF;
const int _groupAndOtherBits = 0x3F;

/// Whether only the owner can access [file] (no group or other bits, mode 0600 or stricter). When it is not, this
/// prints the reason and sets exit code 77, so a secret that others can read stops the start. Windows has no such
/// mode and passes.
bool _isOwnerOnly(File file, String label) {
  if (Platform.isWindows) return true;
  try {
    final mode = file.statSync().mode & _permissionBits;
    if (mode & _groupAndOtherBits == 0) return true;
    stderr.writeln(
      'security error: $label ${file.path} must have 0600 permissions (current: ${mode.toRadixString(8)})',
    );
  } on Object catch (e) {
    stderr.writeln('security error: failed to inspect $label permissions: $e');
  }
  exitCode = 77;
  return false;
}

/// Internal software error (sysexits EX_SOFTWARE).
const int _exitListenerLost = 70;

/// Temporary failure (sysexits EX_TEMPFAIL): the relay that holds the state directory can stop, and a restart
/// then succeeds.
const int _exitStateDirectoryLocked = 75;

/// The listening port when `--port` is absent: `WHPH_RELAY_PORT`, else 8787. The image's health check passes no
/// flags, so a container that listens elsewhere sets this variable and both the relay and the check follow it.
int _defaultPort() => int.tryParse(Platform.environment['WHPH_RELAY_PORT'] ?? '') ?? _defaultRelayPort;

/// Reads the value after the flag at [flagIndex] as an integer in [min]..[max]. Prints the reason and sets
/// exit code 64 when it is missing or out of range, so a typo never silently falls back to a default.
int? _intValue(List<String> args, int flagIndex, int min, int? max) {
  final flag = args[flagIndex];
  final value = flagIndex + 1 < args.length ? int.tryParse(args[flagIndex + 1]) : null;
  if (value == null || value < min || (max != null && value > max)) {
    final range = max == null ? 'an integer of at least $min' : 'an integer from $min to $max';
    stderr.writeln('$flag needs $range');
    exitCode = 64;
    return null;
  }
  return value;
}

String bytesToHex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
