import '../../../core/services/native_sheet_bridge.dart' show NativeSheetRoutes;

/// The list of scheduled tasks.
const scheduledTasksPageId = NativeSheetRoutes.scheduledTasks;

/// Prefix of a task's page; its key ([scheduledTaskKey]) follows.
const scheduledTaskPagePrefix = 'scheduled-task:';

/// Prefix of a task's editor; the task's key ([scheduledTaskKey]), or
/// [scheduledTaskNewKey] for a new task, follows.
const scheduledTaskEditorPagePrefix = 'scheduled-task-edit:';

/// Prefix of an editor's Days page; the editor's key follows.
const scheduledTaskDaysPagePrefix = 'scheduled-task-days:';

/// Prefix of an editor's Advanced Schedule page; the editor's key follows.
const scheduledTaskRulePagePrefix = 'scheduled-task-rule:';

/// The key of the editor of a new task.
const scheduledTaskNewKey = 'new';

/// The key the list's own rows carry.
const scheduledTasksListKey = 'list';

/// Prefix of the rows of the scheduled tasks' pages.
const scheduledTaskRowPrefix = 'scheduled-task.';

/// What a task's page and editor, and their rows, are told apart by: the
/// URI-encoded task id, then `?` and the URI-encoded account when they are
/// for one only.
String scheduledTaskKey(String taskId, {String? accountId}) =>
    Uri.encodeComponent(taskId) +
    (accountId == null ? '' : '?${Uri.encodeComponent(accountId)}');

/// The task [key] ([scheduledTaskKey]) is of.
String scheduledTaskOfKey(String key) =>
    Uri.decodeComponent(key.split('?').first);

/// The only Open WebUI account the pages of [key] ([scheduledTaskKey]) may
/// show, when they are for one.
String? scheduledTaskAccountOfKey(String key) =>
    key.contains('?') ? Uri.decodeComponent(key.split('?').last) : null;

/// The page of task [taskId]: for Open WebUI account [accountId] only when
/// given, as from a tapped notification, else for the account in use.
String scheduledTaskPageId(String taskId, {String? accountId}) =>
    '$scheduledTaskPagePrefix${scheduledTaskKey(taskId, accountId: accountId)}';

/// The editor of task [taskId], or of a new one when it is null; for
/// [accountId] only when given, as opened from such a page.
String scheduledTaskEditorPageId(String? taskId, {String? accountId}) =>
    '$scheduledTaskEditorPagePrefix'
    '${taskId == null ? scheduledTaskNewKey : scheduledTaskKey(taskId, accountId: accountId)}';

/// A row of the scheduled tasks' pages: `scheduled-task.<field>:<key>`, with
/// [extra] after another colon.
String scheduledTaskRowId(String field, String key, [String? extra]) =>
    '$scheduledTaskRowPrefix$field:$key'
    '${extra == null ? '' : ':${Uri.encodeComponent(extra)}'}';
