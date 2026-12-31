import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/tags/services/abstraction/i_tag_repository.dart';
import 'package:whph/core/application/features/tasks/services/abstraction/i_task_tag_repository.dart';
import 'package:acore/acore.dart';
import 'package:whph/core/domain/features/tags/tag.dart';
import 'package:whph/core/domain/features/tasks/task_tag.dart';

class GetListTaskTagsQuery implements IRequest<GetListTaskTagsQueryResponse> {
  late String taskId;
  late int pageIndex;
  late int pageSize;

  GetListTaskTagsQuery({required this.taskId, required this.pageIndex, required this.pageSize});
}

class TaskTagListItem {
  String id;
  String taskId;
  String tagId;
  String tagName;
  String? tagColor;
  TagType tagType;
  int tagOrder;

  TaskTagListItem({
    required this.id,
    required this.taskId,
    required this.tagId,
    required this.tagName,
    this.tagColor,
    this.tagType = TagType.label,
    this.tagOrder = 0,
  });
}

class GetListTaskTagsQueryResponse extends PaginatedList<TaskTagListItem> {
  GetListTaskTagsQueryResponse(
      {required super.items, required super.totalItemCount, required super.pageIndex, required super.pageSize});
}

class GetListTaskTagsQueryHandler implements IRequestHandler<GetListTaskTagsQuery, GetListTaskTagsQueryResponse> {
  late final ITagRepository _tagRepository;
  late final ITaskTagRepository _taskTagRepository;

  GetListTaskTagsQueryHandler({required ITagRepository tagRepository, required ITaskTagRepository taskTagRepository})
      : _tagRepository = tagRepository,
        _taskTagRepository = taskTagRepository;

  @override
  Future<GetListTaskTagsQueryResponse> call(GetListTaskTagsQuery request) async {
    PaginatedList<TaskTag> taskTags = await _taskTagRepository.getList(
      request.pageIndex,
      request.pageSize,
      // A restored task can still link a tag that was deleted meanwhile (0004/FR-016).
      customWhereFilter: CustomWhereFilter(
          "task_id = ? AND tag_id IN (SELECT id FROM tag_table WHERE deleted_date IS NULL)", [request.taskId]),
      customOrder: [CustomOrder(field: 'tag_order', direction: SortDirection.asc)],
    );

    List<TaskTagListItem> listItems = [];
    for (final taskTag in taskTags.items) {
      Tag secondaryTag = (await _tagRepository.getById(taskTag.tagId))!;
      listItems.add(TaskTagListItem(
        id: taskTag.id,
        taskId: taskTag.taskId,
        tagId: taskTag.tagId,
        tagName: secondaryTag.name,
        tagColor: secondaryTag.color,
        tagType: secondaryTag.type,
        tagOrder: taskTag.tagOrder,
      ));
    }
    return GetListTaskTagsQueryResponse(
      items: listItems,
      totalItemCount: taskTags.totalItemCount,
      pageIndex: taskTags.pageIndex,
      pageSize: taskTags.pageSize,
    );
  }
}
