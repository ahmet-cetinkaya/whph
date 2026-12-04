import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_config.dart';
import 'package:whph/core/application/features/sync/services/sync_membership_service.dart';

import '../../../persistence/sync/restore_test_support.dart';
import 'sync_security_test_support.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory scratch;
  final opened = <SecurityDevice>[];

  setUp(() async => scratch = await Directory.systemTemp.createTemp('relay_removed_'));

  tearDown(() async {
    for (final device in opened) {
      await device.database.close();
    }
    opened.clear();
    await scratch.delete(recursive: true);
  });

  Future<SecurityDevice> openDevice(String name) async {
    final device = await SecurityDevice.open(name, scratch);
    opened.add(device);
    return device;
  }

  SyncRelayConfig relayConfig() => SyncRelayConfig(
        url: 'ws://relay.example:8787',
        token: Uint8List.fromList(List.filled(32, 1)),
        fingerprint: Uint8List.fromList(List.filled(32, 2)),
      );

  test('a device removed from its group drops the relay token from its key file', () async {
    final a = await openDevice('a');
    final b = await openDevice('b');
    final c = await openDevice('c');
    await pairDevices(a, b);
    await pairDevices(a, c);
    await a.service.setRelay(relayConfig());
    expect((await a.keyStore.readKeyFile())!.relay, isNotNull);

    await b.service.removeMember(a.memberId);
    await exchange([b, c]);
    await pull(b, a);
    await a.service.refresh();

    expect((await a.service.currentView()).state, SyncGroupState.removedFromGroup);
    expect(a.service.relay, isNull);
    expect((await a.keyStore.readKeyFile())!.relay, isNull, reason: 'the token is gone from the file, not only memory');
  });

  test('a relay set up while the device is in its group stays through an ordinary refresh', () async {
    final a = await openDevice('a');
    final b = await openDevice('b');
    await pairDevices(a, b);
    await a.service.setRelay(relayConfig());

    await a.service.refresh();

    expect((await a.keyStore.readKeyFile())!.relay, isNotNull);
  });
}
