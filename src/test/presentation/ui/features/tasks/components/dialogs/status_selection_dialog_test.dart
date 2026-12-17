import 'dart:async';

import 'package:acore/acore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/queries/get_list_task_statuses_query.dart';
import 'package:whph/main.dart';
import 'package:whph/presentation/ui/features/tasks/components/dialogs/status_selection_dialog.dart';
import 'package:whph/presentation/ui/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';

class _FakeContainer extends Fake implements IContainer {
  final Map<Type, dynamic> _services = {};

  void register<T>(T service) {
    _services[T] = service;
  }

  @override
  T resolve<T>() {
    final service = _services[T];
    if (service == null) {
      throw Exception('Service of type $T not registered in mock container');
    }
    return service as T;
  }
}

/// Answers the status query only when the test completes [response], so the
/// dialog is built before the statuses arrive, as on a real device.
class _DeferredMediator extends Fake implements Mediator {
  final Completer<GetListTaskStatusesQueryResponse> response = Completer();

  @override
  Future<TResponse> send<TRequest extends IRequest<TResponse>, TResponse>(TRequest request) async =>
      await response.future as TResponse;
}

class _FakeTranslationService extends Fake implements ITranslationService {
  @override
  String translate(String key, {Map<String, String>? namedArgs}) => key;
}

const _customStatusName = 'In review';

GetListTaskStatusesQueryResponse _responseWithCustomStatus() => GetListTaskStatusesQueryResponse(
      items: [
        TaskStatusListItem(id: 'custom-1', name: _customStatusName, order: 'a', isBuiltIn: false, isDoneStatus: false),
      ],
      totalItemCount: 1,
      pageIndex: 0,
      pageSize: 100,
    );

void main() {
  /// Builds the dialog and returns the mediator that holds the status query.
  /// The mediator is created here, inside the test zone, so that completing
  /// its future is seen by the widget under test.
  Future<_DeferredMediator> pumpDialog(WidgetTester tester) async {
    final mediator = _DeferredMediator();
    container = _FakeContainer()
      ..register<Mediator>(mediator)
      ..register<ITranslationService>(_FakeTranslationService());
    await tester.pumpWidget(
      MaterialApp(
        home: StatusSelectionDialog(
          selectedStatusId: null,
          onStatusSelected: (_) {},
          translationService: _FakeTranslationService(),
        ),
      ),
    );
    return mediator;
  }

  testWidgets('shows the statuses once the query answers after the first build', (tester) async {
    final mediator = await pumpDialog(tester);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    mediator.response.complete(_responseWithCustomStatus());
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text(TaskTranslationKeys.statusBuiltInTodo), findsOneWidget);
    expect(find.text(_customStatusName), findsOneWidget);
  });

  testWidgets('shows the built-in statuses when the query fails', (tester) async {
    final mediator = await pumpDialog(tester);

    mediator.response.completeError(Exception('query failed'));
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text(TaskTranslationKeys.statusBuiltInDone), findsOneWidget);
  });
}
