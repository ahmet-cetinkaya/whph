import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/presentation/ui/features/tasks/components/task_undo_offers.dart';

void main() {
  late List<String> undone;
  late OverlayState overlay;

  setUp(() => undone = []);

  Future<void> pumpApp(WidgetTester tester, {Widget body = const SizedBox()}) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: body)));
    overlay = tester.state<OverlayState>(find.byType(Overlay).first);
  }

  Future<void> offer(WidgetTester tester, String name) async {
    TaskUndoOffers.show(overlay, message: '$name deleted', undoLabel: 'Undo $name', onUndo: () => undone.add(name));
    await tester.pump();
  }

  Future<void> pressUndoShortcut(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  testWidgets('each deletion is offered for its own 10 seconds', (tester) async {
    await pumpApp(tester);
    await offer(tester, 'A');
    await tester.pump(const Duration(seconds: 3));
    await offer(tester, 'B');

    await tester.pump(const Duration(milliseconds: 6900));
    expect(find.text('Undo A'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Undo A'), findsNothing);
    expect(find.text('Undo B'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Undo B'), findsNothing);
    expect(undone, isEmpty);
  });

  testWidgets('undo takes back only the chosen deletion', (tester) async {
    await pumpApp(tester);
    await offer(tester, 'A');
    await offer(tester, 'B');

    await tester.tap(find.text('Undo A'));
    await tester.pump();

    expect(undone, ['A']);
    expect(find.text('Undo A'), findsNothing);
    expect(find.text('Undo B'), findsOneWidget);
    TaskUndoOffers.clear();
  });

  testWidgets('Ctrl+Z undoes the newest deletion, then the one before', (tester) async {
    await pumpApp(tester);
    await offer(tester, 'A');
    await offer(tester, 'B');

    await pressUndoShortcut(tester);
    await pressUndoShortcut(tester);
    await pressUndoShortcut(tester);

    expect(undone, ['B', 'A']);
  });

  testWidgets('Ctrl+Z in a text field is left to the field', (tester) async {
    await pumpApp(tester, body: const TextField(autofocus: true));
    await offer(tester, 'A');

    await pressUndoShortcut(tester);

    expect(undone, isEmpty);
    TaskUndoOffers.clear();
  });
}
