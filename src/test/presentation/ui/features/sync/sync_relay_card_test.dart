import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/sync/commands/remove_sync_relay_command.dart';
import 'package:whph/core/application/features/sync/commands/set_sync_relay_command.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_status.dart';
import 'package:whph/core/application/features/sync/models/sync_result_category.dart';
import 'package:whph/core/application/features/sync/queries/get_sync_relay_status_query.dart';
import 'package:whph/core/application/features/sync/services/sync_progress_tracker.dart';
import 'package:whph/presentation/ui/features/sync/components/sync_relay_card.dart';

import 'support/sync_test_support.dart';

final String _invitation = 'whph-relay://relay.example:8787/${'ab' * 32}#${'cd' * 32}';

void main() {
  late SyncTestHarness harness;
  SyncRelayStatus? status;
  late SyncProgressTracker tracker;

  setUp(() {
    status = null;
    tracker = SyncProgressTracker();
    harness = SyncTestHarness(extraServices: {SyncProgressTracker: tracker});
    harness.on<GetSyncRelayStatusQuery, SyncRelayStatus?>((_) => status);
    harness.on<SetSyncRelayCommand, void>((_) {
      status = const SyncRelayStatus(address: 'relay.example:8787');
    });
    harness.on<RemoveSyncRelayCommand, void>((_) => status = null);
  });

  Future<void> pumpCard(WidgetTester tester) async {
    await pumpPage(tester, const SyncRelayCard());
    await tester.pump();
  }

  testWidgets('without a relay it offers to add one', (tester) async {
    await pumpCard(tester);

    expect(find.text('Add relay'), findsOneWidget);
    expect(find.text('Remove relay'), findsNothing);
  });

  testWidgets('a text that is not an invitation is refused in the dialog and nothing is sent', (tester) async {
    await pumpCard(tester);
    await tester.tap(find.text('Add relay'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'not an invitation');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(find.text('This is not a valid relay invitation.'), findsOneWidget);
    expect(harness.sentCount<SetSyncRelayCommand>(), 0);
  });

  testWidgets('a valid invitation is sent and the card then shows the relay', (tester) async {
    await pumpCard(tester);
    await tester.tap(find.text('Add relay'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), _invitation);
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(harness.sentRequests.whereType<SetSyncRelayCommand>().single.invitation, _invitation);
    expect(find.text('relay.example:8787'), findsOneWidget);
    expect(find.text('Last sync: Never synced'), findsOneWidget);
  });

  testWidgets('the invitation field hides what is typed', (tester) async {
    await pumpCard(tester);
    await tester.tap(find.text('Add relay'));
    await tester.pumpAndSettle();

    expect(tester.widget<TextField>(find.byType(TextField)).obscureText, isTrue);
  });

  testWidgets('a relay behind with pending keys shows both rows', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787', behindOnRelaySources: 2, newKeysPending: true);
    await pumpCard(tester);

    expect(find.textContaining('Behind on the relay: older changes of 2 sources'), findsOneWidget);
    expect(find.textContaining('New keys pending'), findsOneWidget);
  });

  testWidgets('a synced relay shows neither row', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787');
    await pumpCard(tester);

    expect(find.textContaining('Behind on the relay'), findsNothing);
    expect(find.textContaining('New keys pending'), findsNothing);
  });

  testWidgets('a relay that refuses the device says so, not "needs re-pairing"', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787', lastResult: SyncResultCategory.needsRepairing);
    await pumpCard(tester);

    expect(find.textContaining('The relay refused this device'), findsOneWidget);
    expect(find.text('Needs re-pairing'), findsNothing);
  });

  testWidgets('an unreachable relay shows the shared status text', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787', lastResult: SyncResultCategory.notReachable);
    await pumpCard(tester);

    expect(find.textContaining('reach'), findsWidgets);
  });

  testWidgets('removing asks first, and cancel keeps the relay', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787');
    await pumpCard(tester);

    await tester.tap(find.text('Remove relay'));
    await tester.pumpAndSettle();
    expect(find.text('Remove the relay?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(harness.sentCount<RemoveSyncRelayCommand>(), 0);
    expect(find.text('relay.example:8787'), findsOneWidget);
  });

  testWidgets('confirming removes the relay and the card offers to add one again', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787');
    await pumpCard(tester);

    await tester.tap(find.text('Remove relay'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Remove relay'));
    await tester.pumpAndSettle();

    expect(harness.sentCount<RemoveSyncRelayCommand>(), 1);
    expect(find.text('Add relay'), findsOneWidget);
  });

  testWidgets('a failing add is handled, not thrown out of the button', (tester) async {
    harness.on<SetSyncRelayCommand, void>((_) => throw StateError('disk full'));
    await pumpCard(tester);
    await tester.tap(find.text('Add relay'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _invitation);
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Could not add the relay.'), findsOneWidget);
    expect(find.text('Add relay'), findsOneWidget);
  });

  testWidgets('a failing remove is handled and the relay stays', (tester) async {
    status = const SyncRelayStatus(address: 'relay.example:8787');
    harness.on<RemoveSyncRelayCommand, void>((_) => throw StateError('disk full'));
    await pumpCard(tester);
    await tester.tap(find.text('Remove relay'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Remove relay'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Could not remove the relay.'), findsOneWidget);
    expect(find.text('relay.example:8787'), findsOneWidget);
  });

  testWidgets('a status that cannot be read shows an error, not an empty card', (tester) async {
    final failing = SyncTestHarness(extraServices: {SyncProgressTracker: tracker});
    failing.on<GetSyncRelayStatusQuery, SyncRelayStatus?>((_) => throw StateError('no identity'));

    await pumpCard(tester);

    expect(find.text('Could not load the relay.'), findsOneWidget);
  });

  testWidgets('the status is read again when a session ends', (tester) async {
    await pumpCard(tester);
    expect(find.text('Add relay'), findsOneWidget);

    status = const SyncRelayStatus(address: 'relay.example:8787');
    tracker.begin('peer');
    tracker.end('peer');
    await tester.pumpAndSettle();

    expect(find.text('relay.example:8787'), findsOneWidget);
  });
}
