// First-sync bench: a new device receives 6,000 notes (24,000 cells) over the
// real LAN server on loopback. The median of three runs is the figure the
// first-sync speedup is judged by.
//
// Run: cd src && fvm flutter test --tags perf-sync test/performance_sync/first_sync_bench_test.dart
// Writes: .agents/state/first-sync-speedup/reports/first-sync-bench.md
@Tags(['perf-sync'])
@Timeout(Duration(minutes: 30))
library;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../integration/sync_acceptance/support2/lab.dart';
import '../integration/sync_acceptance/support2/lan_support.dart';
import 'perf_harness.dart';

const int _noteCount = 6000;
const int _cellsPerNote = 4;
const int _runCount = 3;
const String _reportPath = '../.agents/state/first-sync-speedup/reports/first-sync-bench.md';

Future<Duration> _firstSyncOnce() async {
  final lab = await Lab.create();
  try {
    final sender = await lab.add('A');
    final receiver = await lab.add('B', pairWith: sender);
    await sender.appDatabase.transaction(() async {
      for (var index = 0; index < _noteCount; index++) {
        await sender.appDatabase.customStatement(
            "INSERT INTO note_table (id, created_date, title, content) VALUES ('bench-$index', 1700000000, 'n $index', 'body')");
      }
    });
    final recorder = RecordingHost(receiver);
    final server = await startLanServer(recorder);
    final stopwatch = Stopwatch()..start();
    final result = await syncOverLan(sender, receiver, server.port!);
    await recorder.resultAfter(0);
    final elapsed = stopwatch.elapsed;
    expect(result.isComplete, isTrue);
    final received = await receiver.appDatabase.customSelect('SELECT COUNT(*) c FROM note_table').getSingle();
    expect(received.data['c'], _noteCount);
    return elapsed;
  } finally {
    await lab.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test('first sync of $_noteCount notes', () async {
    final runs = <Duration>[];
    for (var run = 0; run < _runCount; run++) {
      runs.add(await _firstSyncOnce());
    }
    final sorted = [...runs]..sort();
    final median = sorted[_runCount ~/ 2];
    final report = PerfReport('First-sync bench - LOOPBACK DESKTOP numbers');
    for (var run = 0; run < _runCount; run++) {
      report.addTime('run ${run + 1}', runs[run]);
    }
    report.addTime('median of $_runCount', median);
    report.add('peak resident memory of the test process', formatMegabytes(ProcessInfo.maxRss));
    final cells = _noteCount * _cellsPerNote;
    final file = File(p.normalize(_reportPath));
    await file.parent.create(recursive: true);
    await file.writeAsString(report.toMarkdown('$_noteCount notes ($cells cells)'));
    // ignore: avoid_print
    print(
        'BENCH $_noteCount notes ($cells cells): runs ${runs.map(formatSeconds).join(', ')}; median ${formatSeconds(median)}; peak memory ${formatMegabytes(ProcessInfo.maxRss)}');
  });
}
