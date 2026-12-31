import 'package:flutter_test/flutter_test.dart';
import 'package:whph/core/application/features/tasks/models/deleted_task_rows.dart';
import 'package:whph/core/application/features/tasks/services/task_trash_grouping.dart';

void main() {
  DeletedTaskRow row(String id, int seconds, {String? parent, String? series, String? cause, bool isOld = true}) =>
      DeletedTaskRow(
        id: id,
        title: id,
        deletedAt: DateTime.utc(2026).add(Duration(seconds: seconds)),
        parentTaskId: parent,
        recurrenceParentId: series,
        causeTaskId: cause,
        isOld: isOld,
      );

  /// The members of each entry by its task, after checking that no row is lost or counted twice.
  Map<String, List<String>> grouped(List<DeletedTaskRow> rows) {
    final entries = {
      for (final entry in groupDeletedTasks(rows))
        entry.task.id: entry.members.map((member) => member.id).toList()..sort(),
    };
    for (final MapEntry(key: taskId, value: memberIds) in entries.entries) {
      expect(memberIds, contains(taskId));
    }
    expect(entries.values.expand((ids) => ids), unorderedEquals(rows.map((row) => row.id)));
    return entries;
  }

  test('a chain longer than a minute does not name an entry after a task outside it', () {
    final rows = [row('child', 0, parent: 'middle'), row('middle', 40, parent: 'top'), row('top', 80)];

    expect(grouped(rows), {
      'child': ['child'],
      'top': ['middle', 'top'],
    });
  });

  test('a task goes where its cause goes, also when the cause is an old deletion', () {
    final rows = [
      row('child', 500, cause: 'middle', isOld: false),
      row('middle', 0, parent: 'top'),
      row('top', 10),
    ];

    expect(grouped(rows), {
      'top': ['child', 'middle', 'top'],
    });
  });

  test('an old occurrence stays with its series when its parent was deleted long before', () {
    final rows = [row('parent', 0), row('series', 600), row('occurrence', 600, parent: 'parent', series: 'series')];

    expect(grouped(rows), {
      'parent': ['parent'],
      'series': ['occurrence', 'series'],
    });
  });

  test('rows that name each other still have entries of their own', () {
    final rows = [row('one', 0, parent: 'two'), row('two', 0, parent: 'one')];

    expect(grouped(rows).keys, unorderedEquals(['one', 'two']));
  });
}
