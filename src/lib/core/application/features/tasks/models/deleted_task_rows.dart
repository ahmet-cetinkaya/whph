/// A deleted task, with what is recorded about its deletion.
class DeletedTaskRow {
  final String id;
  final String title;
  final DateTime deletedAt;
  final String? parentTaskId;
  final String? recurrenceParentId;

  /// The task the deletion was aimed at; `null` for an old deletion, one made
  /// before causes were recorded, and when the cause is not a task.
  final String? causeTaskId;

  /// Whether no cause at all is recorded (an old deletion).
  final bool isOld;

  const DeletedTaskRow({
    required this.id,
    required this.title,
    required this.deletedAt,
    this.parentTaskId,
    this.recurrenceParentId,
    this.causeTaskId,
    required this.isOld,
  });
}

/// A deleted tag link or time record of a task.
class DeletedTaskRelation {
  final String id;
  final String taskId;
  final DateTime deletedAt;
  final String? causeTaskId;
  final bool isOld;

  const DeletedTaskRelation({
    required this.id,
    required this.taskId,
    required this.deletedAt,
    this.causeTaskId,
    required this.isOld,
  });
}
