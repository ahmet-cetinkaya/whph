import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_trash_repository.dart';
import 'package:whph/core/application/features/tasks/services/task_trash_grouping.dart';

class GetTaskTrashQuery implements IRequest<GetTaskTrashQueryResponse> {}

class GetTaskTrashQueryResponse {
  final List<TaskTrashEntry> entries;

  GetTaskTrashQueryResponse({required this.entries});
}

class GetTaskTrashQueryHandler implements IRequestHandler<GetTaskTrashQuery, GetTaskTrashQueryResponse> {
  final ITaskTrashRepository _trashRepository;

  GetTaskTrashQueryHandler({required ITaskTrashRepository trashRepository}) : _trashRepository = trashRepository;

  @override
  Future<GetTaskTrashQueryResponse> call(GetTaskTrashQuery request) async =>
      GetTaskTrashQueryResponse(entries: groupDeletedTasks(await _trashRepository.getDeletedTasks()));
}
