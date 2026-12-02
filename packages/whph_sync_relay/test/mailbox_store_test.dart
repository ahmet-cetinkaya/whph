import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:whph_sync_core/whph_sync_core.dart';
import 'package:whph_sync_relay/whph_sync_relay.dart';

void main() {
  late Directory tempDir;
  late RelayConfig config;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('whph-relay-mailbox-');
    config = const RelayConfig(mailboxBytesLimit: 1024, mailboxCountLimit: 3);
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  MailboxStore newStore() => MailboxStore(Directory('${tempDir.path}/group1'), config);

  OriginId origin(int byte) => OriginId(Uint8List.fromList(List.filled(16, byte)));

  Uint8List frame(int size) => Uint8List.fromList(List.filled(size, 7));

  test('stores and loads envelopes ordered by origin then seq', () {
    final store = newStore();
    store.store('m2', origin(2), 5, 5, frame(10));
    store.store('m1', origin(1), 9, 9, frame(10));
    store.store('m1', origin(1), 3, 3, frame(10));

    final loaded = store.load('m1');
    expect(loaded.map((e) => e.fromSeq), [3, 9]);
    expect(store.load('m2').map((e) => e.fromSeq), [5]);
  });

  test('delete removes exactly the acked range (FR-106)', () {
    final store = newStore();
    store.store('m1', origin(1), 3, 3, frame(10));
    store.store('m1', origin(1), 4, 4, frame(10));

    store.delete('m1', origin(1), 3, 3);

    expect(store.load('m1').map((e) => e.fromSeq), [4]);
  });

  test('mailbox cap refuses the N+1th member (FR-107)', () {
    final store = newStore();
    store.mailboxFor('m1');
    store.mailboxFor('m2');
    store.mailboxFor('m3');
    expect(() => store.mailboxFor('m4'), throwsA(isA<MailboxCapExceeded>()));
    // Existing mailboxes keep working.
    expect(store.mailboxFor('m2').existsSync(), isTrue);
  });

  test('byte bound evicts oldest first and counts it (FR-107)', () {
    final store = newStore();
    store.store('m1', origin(1), 1, 1, frame(400));
    sleep(const Duration(milliseconds: 5));
    store.store('m1', origin(1), 2, 2, frame(400));
    sleep(const Duration(milliseconds: 5));
    store.store('m1', origin(1), 3, 3, frame(400)); // Over the 1024 bound.

    final remaining = store.load('m1').map((e) => e.fromSeq).toList();
    expect(remaining, isNot(contains(1))); // Oldest evicted.
    expect(store.takeEvictionCounters()['m1'], greaterThan(0));
    expect(store.takeEvictionCounters(), isEmpty); // Counters consumed.
  });

  test('sweep reclaims empty never-delivered mailboxes (FR-107)', () {
    final store = newStore();
    final box = store.mailboxFor('ghost');
    expect(box.existsSync(), isTrue);

    // Make it older than the reclaim window by checking statSync().modified or using a custom config/clock,
    // or by passing a short idleMailboxReclaimAfter config.
    final shortConfig = RelayConfig(
      mailboxBytesLimit: 1024,
      mailboxCountLimit: 3,
      idleMailboxReclaimAfter: const Duration(milliseconds: 10),
    );
    final shortStore = MailboxStore(Directory('${tempDir.path}/group_short'), shortConfig);
    final shortBox = shortStore.mailboxFor('ghost');
    expect(shortBox.existsSync(), isTrue);
    sleep(const Duration(milliseconds: 20));
    shortStore.sweep();
    expect(shortBox.existsSync(), isFalse);
  });

  test('dormant groups are detected and reclaimable (FR-110)', () {
    final store = MailboxStore(
      Directory('${tempDir.path}/group2'),
      const RelayConfig(dormantAfter: Duration(days: 30), reclaimAfter: Duration(days: 90)),
    );
    expect(store.isDormant, isFalse);

    store.store('m1', origin(1), 1, 1, frame(10));
    store.recordCompletedSession();
    expect(store.isDormant, isFalse);

    // Simulate the passage of time by back-dating the meta file.
    store.backdateLastSessionForTest(const Duration(days: 95));
    expect(store.isDormant, isTrue);
    expect(store.isReclaimable, isTrue);

    store.sweep();
    expect(store.load('m1'), isEmpty); // Storage reclaimed.
  });

  test('completed session persists last-seen across restart', () {
    final dir = Directory('${tempDir.path}/group3');
    final first = MailboxStore(dir, config);
    first.recordCompletedSession();
    final stamp = first.lastCompletedSession;
    expect(stamp, isNotNull);

    final second = MailboxStore(dir, config);
    expect(second.lastCompletedSession, stamp);
  });

  test('pins persist across a restart and refuse a different static (M1)', () {
    final dir = Directory('${tempDir.path}/pins');
    final first = MailboxStore(dir, config);
    expect(first.checkOrPin('A', 'aa'), isTrue);
    expect(first.checkOrPin('A', 'bb'), isFalse);

    final second = MailboxStore(dir, config);
    expect(second.checkOrPin('A', 'bb'), isFalse, reason: 'the pin survived the restart');
    expect(second.checkOrPin('A', 'aa'), isTrue);
  });

  test('pins are bounded by the mailbox cap (M1)', () {
    final store = newStore();
    for (final id in ['m1', 'm2', 'm3']) {
      expect(store.checkOrPin(id, 'aa'), isTrue);
    }
    expect(() => store.checkOrPin('m4', 'aa'), throwsA(isA<MailboxCapExceeded>()));
  });

  test('member ids never escape the mailbox directory and never collide (M7)', () {
    final store = MailboxStore(Directory('${tempDir.path}/group1'), const RelayConfig());
    final root = '${tempDir.path}/group1/mailbox';
    for (final id in ['..', '.', 'a/b', 'a_b', '../x']) {
      expect(store.mailboxFor(id).parent.path, root, reason: id);
    }
    expect(store.mailboxFor('a/b').path, isNot(store.mailboxFor('a_b').path));
    expect(store.memberIds(), containsAll(['..', '.', 'a/b', 'a_b', '../x']));
    expect(MailboxStore.isValidMemberId(''), isFalse);
    expect(MailboxStore.isValidMemberId('a\nb'), isFalse);
    expect(MailboxStore.isValidMemberId('x' * (MailboxStore.maxMemberIdBytes + 1)), isFalse);
  });

  test('writes leave no temporary files and a stray temp file is never served (M3)', () {
    final store = newStore();
    store.store('m1', origin(1), 1, 1, frame(10));
    final box = store.mailboxFor('m1');
    expect(box.listSync().whereType<File>().map((f) => f.path), everyElement(endsWith('.env')));

    File('${box.path}/${'01' * 16}-9-10.env.tmp').writeAsBytesSync([1, 2, 3]);
    expect(store.load('m1').map((e) => e.fromSeq), [1]);
  });

  test('a group turns dormant in meta.json at 30 days, before reclaim (L5)', () {
    final dir = Directory('${tempDir.path}/dormant');
    final store = MailboxStore(dir, const RelayConfig());
    store.recordCompletedSession();
    store.backdateLastSessionForTest(const Duration(days: 35));
    store.sweep();
    expect(store.isDormantNoted, isTrue);
    expect(MailboxStore(dir, const RelayConfig()).isDormantNoted, isTrue, reason: 'persisted in meta.json');
  });
}
