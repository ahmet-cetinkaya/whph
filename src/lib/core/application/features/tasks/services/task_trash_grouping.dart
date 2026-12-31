import 'package:whph/core/application/features/tasks/models/deleted_task_rows.dart';

/// Old deletions count as one when their times are this close (FR-004).
const Duration oldDeletionWindow = Duration(seconds: 60);

/// One deletion as the Trash shows it, named after the task it was aimed at.
class TaskTrashEntry {
  final DeletedTaskRow task;

  /// Every task of the entry, the deepest first and [task] last.
  final List<DeletedTaskRow> members;

  const TaskTrashEntry({required this.task, required this.members});
}

/// Whether two old deletions are close enough to be one.
bool isWithinOldDeletionWindow(DateTime first, DateTime second) => first.difference(second).abs() <= oldDeletionWindow;

/// Puts every deleted task into exactly one entry, newest entry first.
List<TaskTrashEntry> groupDeletedTasks(List<DeletedTaskRow> rows) {
  final byId = {for (final row in rows) row.id: row};
  final membersByRoot = <String, List<DeletedTaskRow>>{};
  for (final row in rows) {
    var root = _rootOf(row, byId, {});
    // Rows that name each other have no common root: each keeps an entry that contains itself.
    if (_rootOf(root, byId, {}) != root) root = row;
    membersByRoot.putIfAbsent(root.id, () => []).add(row);
  }
  final entries = [
    for (final MapEntry(key: rootId, value: members) in membersByRoot.entries)
      TaskTrashEntry(task: byId[rootId]!, members: _deepestFirst(members, rootId)),
  ];
  return entries..sort((a, b) => b.task.deletedAt.compareTo(a.task.deletedAt));
}

/// The task that names the entry of [row]. [below] holds the rows already passed, to stop at a loop.
DeletedTaskRow _rootOf(DeletedTaskRow row, Map<String, DeletedTaskRow> byId, Set<String> below) {
  below.add(row.id);
  if (!row.isOld) {
    // The recorded cause while that task is itself deleted, else the task alone (FR-023).
    final cause = byId[row.causeTaskId];
    return cause == null || below.contains(cause.id) ? row : _rootOf(cause, byId, below);
  }
  // An old deletion joins its parent's or series' entry if that entry was deleted at about the same time (FR-004).
  for (final aboveId in [row.parentTaskId, row.recurrenceParentId]) {
    final above = byId[aboveId];
    if (above == null || !above.isOld || below.contains(above.id)) continue;
    final root = _rootOf(above, byId, {...below});
    if (isWithinOldDeletionWindow(root.deletedAt, row.deletedAt)) return root;
  }
  return row;
}

List<DeletedTaskRow> _deepestFirst(List<DeletedTaskRow> members, String rootId) {
  final byId = {for (final member in members) member.id: member};
  int depth(DeletedTaskRow member) {
    var steps = 0;
    final seen = <String>{};
    DeletedTaskRow? current = member;
    while (current != null && current.id != rootId && seen.add(current.id)) {
      current = byId[current.parentTaskId] ?? byId[current.recurrenceParentId];
      steps++;
    }
    return steps;
  }

  final depths = {for (final member in members) member.id: member.id == rootId ? -1 : depth(member)};
  return [...members]..sort((a, b) => depths[b.id]!.compareTo(depths[a.id]!));
}
