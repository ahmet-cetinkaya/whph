import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:acore/acore.dart' show ILogger;
import 'package:flutter_test/flutter_test.dart';
import 'package:mediatr/mediatr.dart';
import 'package:mockito/mockito.dart' hide Fake;
import 'package:whph/core/application/features/settings/commands/save_setting_command.dart';
import 'package:whph/presentation/ui/features/tasks/components/task_undo_offers.dart';
import 'package:whph/presentation/ui/shared/components/color_picker/color_picker.dart';
import 'package:whph/presentation/ui/shared/constants/app_theme.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_theme_service.dart';
import 'package:whph/presentation/ui/shared/services/theme_service/theme_service.dart';

void main() {
  late List<String> undone;
  late OverlayState overlay;

  setUp(() => undone = []);
  // A failed test must not leave its message on screen for the next one.
  tearDown(TaskUndoOffers.clear);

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

  double contrast(Color a, Color b) {
    final luminances = [a.computeLuminance(), b.computeLuminance()]..sort();
    return (luminances.last + 0.05) / (luminances.first + 0.05);
  }

  testWidgets('Undo can be read on its message with every accent, in both themes', (tester) async {
    final themes = ThemeService(mediator: _AcceptingMediator(), logger: _SilentLogger());
    // The picker's second tab allows any colour, so white stands for the light end of it.
    for (final accent in [AppTheme.primaryColor, ...ColorPicker.paletteColors, Colors.white]) {
      for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
        await themes.setThemeMode(mode);
        await themes.setCustomAccentColor(accent);
        await tester.pumpWidget(
            MaterialApp(theme: themes.themeData, themeAnimationDuration: Duration.zero, home: const Scaffold()));
        overlay = tester.state<OverlayState>(find.byType(Overlay).first);
        await offer(tester, 'A');

        final label =
            tester.widget<RichText>(find.descendant(of: find.text('Undo A'), matching: find.byType(RichText)));
        final bar = tester.widget<Card>(find.byType(Card));
        expect(contrast(label.text.style!.color!, bar.color!), greaterThanOrEqualTo(4.5),
            reason: '$accent in the ${mode.name} theme');

        TaskUndoOffers.clear();
        await tester.pump();
      }
    }
  });

  group('the message', () {
    const keyboardHeight = 300.0;

    Future<void> pumpPhone(WidgetTester tester, {Size size = const Size(400, 800), double keyboard = 0}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          bottomNavigationBar: size.width < AppTheme.screenMedium
              ? BottomNavigationBar(items: const [
                  BottomNavigationBarItem(icon: Icon(Icons.today), label: 'Today'),
                  BottomNavigationBarItem(icon: Icon(Icons.done), label: 'Tasks'),
                ])
              : null,
        ),
      ));
      overlay = tester.state<OverlayState>(find.byType(Overlay).first);
      await offer(tester, 'A');
    }

    testWidgets('stands above the tab bar', (tester) async {
      await pumpPhone(tester);

      expect(tester.getRect(find.byType(Card)).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(BottomNavigationBar)).top));
      TaskUndoOffers.clear();
    });

    testWidgets('stands above the keyboard', (tester) async {
      await pumpPhone(tester, keyboard: keyboardHeight);

      final bottom = tester.getRect(find.byType(Card)).bottom;
      expect(bottom, lessThanOrEqualTo(800 - keyboardHeight));
      expect(bottom, greaterThan(800 - keyboardHeight - 20), reason: 'no tab bar gap on top of the keyboard');
      TaskUndoOffers.clear();
    });

    testWidgets('stays at the bottom edge of a wide screen', (tester) async {
      await pumpPhone(tester, size: const Size(1200, 800));

      expect(tester.getRect(find.byType(Card)).bottom, greaterThan(780));
      TaskUndoOffers.clear();
    });
  });
}

class _AcceptingMediator extends Fake implements Mediator {
  @override
  Future<TResponse> send<TRequest extends IRequest<TResponse>, TResponse>(TRequest request) async =>
      SaveSettingCommandResponse(id: 'setting', createdDate: DateTime(2026)) as TResponse;
}

class _SilentLogger extends Mock implements ILogger {}
