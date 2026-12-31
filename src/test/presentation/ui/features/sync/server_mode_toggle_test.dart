import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/presentation/ui/features/sync/pages/sync_devices_page/components/server_mode_toggle.dart';

void main() {
  Future<void> pump(WidgetTester tester, {String? warning, VoidCallback? onOpenBatterySettings}) =>
      tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ServerModeToggle(
            isServerMode: true,
            onToggle: () {},
            title: 'title',
            subtitle: 'subtitle',
            limits: 'limits',
            notificationsOffWarning: warning,
            batterySettingsLabel: 'battery',
            onOpenBatterySettings: onOpenBatterySettings ?? () {},
          ),
        ),
      ));

  testWidgets('warns while notifications are off', (tester) async {
    await pump(tester, warning: 'notifications off');

    expect(find.text('notifications off'), findsOneWidget);
    expect(find.text('limits'), findsOneWidget);
  });

  testWidgets('shows no warning while notifications are allowed', (tester) async {
    await pump(tester);

    expect(find.text('notifications off'), findsNothing);
  });

  testWidgets('opens the battery settings', (tester) async {
    var openCount = 0;
    await pump(tester, onOpenBatterySettings: () => openCount++);

    await tester.tap(find.text('battery'));

    expect(openCount, 1);
  });
}
