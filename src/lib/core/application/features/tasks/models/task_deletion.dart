/// What one deletion removed, so that Undo can bring back exactly that. Each
/// list is in deletion order: a subtask or occurrence before the task it hangs on.
class TaskDeletion {
  final String title;
  final List<String> taskIds = [];
  final List<String> taskTagIds = [];
  final List<String> timeRecordIds = [];

  TaskDeletion({required this.title});
}
