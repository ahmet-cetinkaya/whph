import 'package:acore/acore.dart' show IContainer;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/commands/restore_task_trash_entry_command.dart';
import 'package:whph/core/application/features/tasks/models/deleted_task_rows.dart';
import 'package:whph/core/application/features/tasks/queries/get_task_trash_query.dart';
import 'package:whph/core/application/features/tasks/services/task_trash_grouping.dart';
import 'package:whph/main.dart' as app_main;
import 'package:whph/presentation/ui/features/tasks/constants/task_translation_keys.dart';
import 'package:whph/presentation/ui/features/tasks/pages/task_trash_page.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';

void main() {
  late _TrashMediator mediator;

  setUp(() {
    mediator = _TrashMediator();
    app_main.container = _Container({Mediator: mediator, ITranslationService: _KeyTranslations()});
  });

  Future<void> openTrash(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(navigatorKey: app_main.navigatorKey, home: const TaskTrashPage()));
    await tester.pumpAndSettle();
  }

  testWidgets('an empty Trash says so', (tester) async {
    await openTrash(tester);

    expect(find.text(TaskTranslationKeys.trashEmpty), findsOneWidget);
  });

  testWidgets('a Trash that cannot be read offers to try again and never says it is empty', (tester) async {
    mediator.loadFails = true;
    await openTrash(tester);

    expect(find.text(TaskTranslationKeys.trashLoadError), findsOneWidget);
    expect(find.text(TaskTranslationKeys.trashEmpty), findsNothing);

    mediator.loadFails = false;
    await tester.tap(find.text(TaskTranslationKeys.trashRetry));
    await tester.pumpAndSettle();

    expect(find.text(TaskTranslationKeys.trashEmpty), findsOneWidget);
  });

  testWidgets('restoring an entry takes it off the list', (tester) async {
    mediator.titles = ['Groceries'];
    await openTrash(tester);

    await tester.tap(find.text(TaskTranslationKeys.trashRestore));
    await tester.pumpAndSettle();

    expect(mediator.restored, ['Groceries']);
    expect(find.text('Groceries'), findsNothing);
  });

  testWidgets('a restore that fails says so and keeps the entry', (tester) async {
    mediator
      ..titles = ['Groceries']
      ..restoreFails = true;
    await openTrash(tester);

    await tester.tap(find.text(TaskTranslationKeys.trashRestore));
    await tester.pumpAndSettle();

    expect(find.text(TaskTranslationKeys.trashRestoreError), findsOneWidget);
    expect(find.text('Groceries'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 10));
  });
}

class _TrashMediator extends Fake implements Mediator {
  List<String> titles = [];
  final List<String> restored = [];
  bool loadFails = false;
  bool restoreFails = false;

  @override
  Future<R> send<T extends IRequest<R>, R extends Object?>(T request) async {
    final Object sent = request;
    if (sent is RestoreTaskTrashEntryCommand) {
      if (restoreFails) throw StateError('unwritable');
      restored.add(sent.taskId);
      titles.remove(sent.taskId);
      return RestoreTaskTrashEntryCommandResponse() as R;
    }
    if (loadFails) throw StateError('unreadable');
    final rows = [
      for (final title in titles) DeletedTaskRow(id: title, title: title, deletedAt: DateTime.utc(2030), isOld: false)
    ];
    return GetTaskTrashQueryResponse(entries: groupDeletedTasks(rows)) as R;
  }
}

class _KeyTranslations extends Fake implements ITranslationService {
  @override
  String translate(String key, {Map<String, String>? namedArgs}) => key;
}

class _Container extends Fake implements IContainer {
  final Map<Type, Object> services;

  _Container(this.services);

  @override
  T resolve<T>([String? name]) => services[T] as T;
}
