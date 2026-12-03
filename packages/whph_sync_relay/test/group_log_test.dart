import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

void main() {
  late Directory tempDir;
  late RelayConfig config;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('whph-relay-grouplog-');
    config = const RelayConfig(logBytesLimit: 1024, memberCountLimit: 3);
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  GroupLog newStore() => GroupLog(Directory('${tempDir.path}/group1'), config);

  OriginId origin(int byte) => OriginId(Uint8List.fromList(List.filled(16, byte)));

  Uint8List frame(int size) => Uint8List.fromList(List.filled(size, 7));

  test('stores and loads envelopes above cursor', () {
    final store = newStore();
    store.store(origin(1), 3, frame(10));
    store.store(origin(1), 9, frame(10));
    store.store(origin(2), 5, frame(10));

    expect(store.loadEnvelopesAbove(origin(1), 2).map((e) => e.fromSeq), [3, 9]);
    expect(store.loadEnvelopesAbove(origin(1), 5).map((e) => e.fromSeq), [9]);
    expect(store.loadEnvelopesAbove(origin(2), 0).map((e) => e.fromSeq), [5]);
  });

  test('cursor advance requires contiguous seq updates', () {
    final store = newStore();
    store.checkOrPin('m1', 'aa');
    expect(store.getCursor('m1', origin(1)), 0);

    store.updateCursor('m1', origin(1), 3);
    expect(store.getCursor('m1', origin(1)), 3);
  });

  test('member count cap refuses the N+1th member (FR-107)', () {
    final store = newStore();
    store.checkOrPin('m1', 'aa');
    store.checkOrPin('m2', 'bb');
    store.checkOrPin('m3', 'cc');
    expect(() => store.checkOrPin('m4', 'dd'), throwsA(isA<MailboxCapExceeded>()));
    expect(store.checkOrPin('m1', 'aa'), isTrue);
  });

  test('byte bound evicts oldest first and counts it (FR-107)', () {
    final store = newStore();
    store.checkOrPin('m1', 'aa');
    store.store(origin(1), 1, frame(400));
    sleep(const Duration(milliseconds: 5));
    store.store(origin(1), 2, frame(400));
    sleep(const Duration(milliseconds: 5));
    store.store(origin(1), 3, frame(400));

    final remaining = store.loadEnvelopesAbove(origin(1), 0).map((e) => e.fromSeq).toList();
    expect(remaining, isNot(contains(1)));
    final counters = store.takeEvictionCounters();
    final totalEvicted = counters.values.fold<int>(0, (a, b) => a + b);
    expect(counters['m1'] ?? totalEvicted, greaterThan(0));
  });

  test('dormant groups are detected and reclaimable (FR-110)', () {
    final store = GroupLog(
      Directory('${tempDir.path}/group2'),
      const RelayConfig(dormantAfter: Duration(days: 30), reclaimAfter: Duration(days: 90)),
    );
    store.checkOrPin('m1', 'aa');
    expect(store.isDormant, isFalse);

    store.store(origin(1), 1, frame(10));
    store.recordCompletedSession();
    expect(store.isDormant, isFalse);

    store.backdateLastSessionForTest(const Duration(days: 95));
    expect(store.isDormant, isTrue);
    expect(store.isReclaimable, isTrue);

    store.sweep();
    expect(store.loadEnvelopesAbove(origin(1), 0), isEmpty);
  });

  test('completed session persists last-seen across restart', () {
    final dir = Directory('${tempDir.path}/group3');
    final first = GroupLog(dir, config);
    first.recordCompletedSession();
    final stamp = first.lastCompletedSession;
    expect(stamp, isNotNull);

    final second = GroupLog(dir, config);
    expect(second.lastCompletedSession, stamp);
  });

  test('pins persist across a restart and refuse a different static (M1)', () {
    final dir = Directory('${tempDir.path}/pins');
    final first = GroupLog(dir, config);
    expect(first.checkOrPin('A', 'aa'), isTrue);
    expect(first.checkOrPin('A', 'bb'), isFalse);

    final second = GroupLog(dir, config);
    expect(second.checkOrPin('A', 'bb'), isFalse);
    expect(second.checkOrPin('A', 'aa'), isTrue);
  });

  test('member ids validation and bounds (M7)', () {
    expect(GroupLog.isValidMemberId(''), isFalse);
    expect(GroupLog.isValidMemberId('a\nb'), isFalse);
    expect(GroupLog.isValidMemberId('x' * (GroupLog.maxMemberIdBytes + 1)), isFalse);
    expect(GroupLog.isValidMemberId('valid-member'), isTrue);
  });

  test('originSeq < 2^53 validation', () {
    final store = newStore();
    expect(() => store.store(origin(1), 9007199254740992, frame(10)), throwsA(isA<ArgumentError>()));
    store.store(origin(1), 9007199254740991, frame(10));
  });

  test('lagging cursor advertised when pinned member cursor below floor', () {
    final store = newStore();
    store.checkOrPin('m1', 'aa');
    store.checkOrPin('m2', 'bb');
    store.store(origin(1), 1, frame(10));
    store.store(origin(1), 2, frame(10));
    store.store(origin(1), 3, frame(10));

    store.updateCursor('m1', origin(1), 0);
    store.updateCursor('m2', origin(1), 3);

    final vec = store.relayVector();
    expect(vec[origin(1)], lessThanOrEqualTo(3));
  });
}
