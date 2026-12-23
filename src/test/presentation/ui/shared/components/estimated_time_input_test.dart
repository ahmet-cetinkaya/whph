import 'package:acore/acore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whph/main.dart';
import 'package:whph/presentation/ui/shared/components/estimated_time_input.dart';
import 'package:whph/presentation/ui/shared/constants/shared_translation_keys.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';

class _FakeContainer extends Fake implements IContainer {
  @override
  T resolve<T>() {
    if (T == ITranslationService) return _FakeTranslationService() as T;
    throw Exception('Service of type $T not registered in mock container');
  }
}

/// Returns the last part of a key so labels stay short enough for the small picker dialog.
class _FakeTranslationService extends Fake implements ITranslationService {
  @override
  String translate(String key, {Map<String, String>? namedArgs}) => key.split('.').last;
}

const _minutesPerDay = 1440;
const _minutesPerHour = 60;

/// 6 days, 15 hours and 30 minutes: each wheel shows numbers the others do not,
/// so a wheel's highlighted number can be found by its text.
const _initialMinutes = 6 * _minutesPerDay + 15 * _minutesPerHour + 30;

/// Logical size of the phone in the report that asked for typed input.
const _phoneScreenSize = Size(392, 874);

void main() {
  setUp(() => container = _FakeContainer());

  Future<List<int>> openPicker(WidgetTester tester) async {
    tester.view.physicalSize = _phoneScreenSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final savedValues = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EstimatedTimeInput(totalMinutes: _initialMinutes, onValueChanged: savedValues.add),
        ),
      ),
    );
    await tester.tap(find.byType(EstimatedTimeInput));
    await tester.pumpAndSettle();
    return savedValues;
  }

  Future<void> typeIntoWheel(WidgetTester tester, {required String highlightedNumber, required String typed}) async {
    await tester.tap(find.text(highlightedNumber));
    await tester.pump();
    await tester.enterText(find.byType(TextField), typed);
    await tester.tap(find.text(SharedTranslationKeys.doneButton.split('.').last));
    await tester.pumpAndSettle();
  }

  testWidgets('saves the minutes typed into the minutes wheel', (tester) async {
    final savedValues = await openPicker(tester);

    await typeIntoWheel(tester, highlightedNumber: '30', typed: '45');

    expect(savedValues, [6 * _minutesPerDay + 15 * _minutesPerHour + 45]);
  });

  testWidgets('limits a typed value to the range of its wheel', (tester) async {
    final savedValues = await openPicker(tester);

    await typeIntoWheel(tester, highlightedNumber: '15', typed: '99');

    expect(savedValues, [6 * _minutesPerDay + 23 * _minutesPerHour + 30]);
  });
}
