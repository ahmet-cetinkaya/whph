import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/sync/models/sync_run_report.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_background_execution.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_peer_connector.dart';
import 'package:whph/core/application/features/sync/services/abstraction/i_sync_runner.dart';
import 'package:whph/core/application/features/sync/services/background_sync_service.dart';
import 'package:whph/core/application/features/sync/services/sync_scheduler.dart';

class _FakeExecution implements IBackgroundExecution {
  final List<String> calls = [];
  bool? savedServerMode;
  bool accepts = true;
  Future<void> Function()? stopRequest;

  @override
  Future<bool> start() async {
    calls.add('start');
    return accepts;
  }

  @override
  Future<void> stop() async => calls.add('stop');

  @override
  Future<bool?> readServerMode() async => savedServerMode;

  @override
  Future<void> saveServerMode(bool isEnabled) async => savedServerMode = isEnabled;

  @override
  void setStopRequestHandler(Future<void> Function() handler) => stopRequest = handler;
}

class _FakeServer implements ISyncServerControl {
  final _changes = StreamController<bool>.broadcast(sync: true);
  bool canBind = true;

  @override
  bool isRunning = false;

  @override
  Stream<bool> get runningChanges => _changes.stream;

  @override
  Future<bool> start() async {
    if (!canBind) return false;
    _changes.add(isRunning = true);
    return true;
  }

  @override
  Future<void> stop() async => _changes.add(isRunning = false);
}

class _CountingRunner implements ISyncRunner {
  int runCount = 0;

  @override
  Future<SyncRunReport> syncAll() async {
    runCount++;
    return const SyncRunReport();
  }

  @override
  Future<SyncRunReport> syncPeer(String memberId) => syncAll();
}

void main() {
  late _FakeExecution execution;
  late _FakeServer server;
  var hadSyncedServerMode = false;

  BackgroundSyncService createService() => BackgroundSyncService(
        execution: execution,
        server: server,
        hadSyncedServerMode: () async => hadSyncedServerMode,
      );

  setUp(() {
    execution = _FakeExecution();
    server = _FakeServer();
    hadSyncedServerMode = false;
  });

  test('a device that never chose starts nothing', () async {
    await createService().restoreServerMode();

    expect(server.isRunning, isFalse);
    expect(execution.calls, isEmpty);
  });

  test('a synced server mode value starts nothing and raises the notice once', () async {
    hadSyncedServerMode = true;
    final service = createService();

    await service.restoreServerMode();
    final first = await service.takePerDeviceNotice();
    final second = await service.takePerDeviceNotice();

    expect((first, second), (true, false));
    expect(server.isRunning, isFalse);
    expect(execution.calls, isEmpty);
  });

  test('server mode on is saved, held, and restored at the next start', () async {
    await createService().turnServerModeOn();
    server = _FakeServer();

    await createService().restoreServerMode();

    expect(execution.savedServerMode, isTrue);
    expect(server.isRunning, isTrue);
    expect(execution.calls, ['start', 'start']);
  });

  test('a server that cannot start is neither saved nor held', () async {
    server.canBind = false;

    expect(await createService().turnServerModeOn(), isFalse);
    expect(execution.savedServerMode, isNull);
    expect(execution.calls, isEmpty);
  });

  test('turning server mode off releases the execution', () async {
    final service = createService();
    await service.turnServerModeOn();

    await service.turnServerModeOff();

    expect(execution.savedServerMode, isFalse);
    expect(server.isRunning, isFalse);
    expect(execution.calls, ['start', 'stop']);
  });

  test('a Stop from outside turns server mode off without starting anything again', () async {
    final service = createService();
    await service.turnServerModeOn();
    final running = Completer<void>();
    final sync = service.whileSyncing(() => running.future);
    await Future<void>.delayed(Duration.zero);
    execution.calls.clear();

    await execution.stopRequest!();

    expect(execution.savedServerMode, isFalse);
    expect(server.isRunning, isFalse);
    expect(execution.calls, isEmpty);
    running.complete();
    await sync;
    expect(execution.calls, ['stop']);
  });

  test('a sync now holds the execution from start to end', () async {
    final report = await createService().whileSyncing(() async {
      expect(execution.calls, ['start']);
      return const SyncRunReport(peers: []);
    });

    expect(report.peers, isEmpty);
    expect(execution.calls, ['start', 'stop']);
  });

  test('a sync that fails still releases the execution', () async {
    await expectLater(createService().whileSyncing<void>(() async => throw StateError('x')), throwsStateError);

    expect(execution.calls, ['start', 'stop']);
  });

  test('a refused start is tried again when the app is visible', () async {
    execution.accepts = false;
    final service = createService();
    await service.turnServerModeOn();

    await service.onAppVisible();

    expect(server.isRunning, isTrue);
    expect(execution.calls, ['start', 'start']);
  });

  test('a visible app with nothing to hold starts nothing', () async {
    await createService().onAppVisible();

    expect(execution.calls, isEmpty);
  });

  test('a Stop from outside is not undone when the app comes back during a sync', () async {
    final service = createService();
    final running = Completer<void>();
    final sync = service.whileSyncing(() => running.future);
    await Future<void>.delayed(Duration.zero);
    await execution.stopRequest!();
    execution.calls.clear();

    await service.onAppVisible();

    expect(execution.calls, isEmpty);
    running.complete();
    await sync;
  });

  test('a server stopped by someone else releases the execution', () async {
    final service = createService();
    await service.turnServerModeOn();
    execution.calls.clear();

    await server.stop();
    await service.onAppVisible();

    expect(execution.calls, ['stop']);
  });

  test('the end of a sync starts nothing while server mode is on', () async {
    final service = createService();
    await service.turnServerModeOn();

    await service.whileSyncing(() async {});

    expect(execution.calls, ['start', 'start']);
  });

  test('a timer run holds nothing', () {
    fakeAsync((async) {
      createService();
      final runner = _CountingRunner();
      final scheduler = SyncScheduler(runner)..start();

      async.elapse(defaultSyncInterval);
      scheduler.stop();

      expect(runner.runCount, 1);
      expect(execution.calls, isEmpty);
    });
  });
}
