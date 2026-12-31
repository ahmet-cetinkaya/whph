/// SQL condition that [column] names a tag that is not deleted. A link or a rule can outlive its tag: a paired device
/// adds one while the tag is deleted here, and app usage tag rules are not removed with their tag.
String liveTagCondition([String column = 'tag_id']) =>
    '$column IN (SELECT id FROM tag_table WHERE deleted_date IS NULL)';
