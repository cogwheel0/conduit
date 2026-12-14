import 'package:meta/meta.dart';

import 'package:conduit_core/features/automations/automation_schedule.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';

/// Why a draft cannot be saved yet.
enum AutomationDraftIssue {
  nameRequired,
  promptRequired,
  modelRequired,

  /// The model is not one the account can pick now. A saved id stays in the
  /// draft, but the task cannot be saved until a compatible model is chosen.
  modelUnavailable,
  channelRequired,
  channelUnavailable,
  folderUnavailable,

  /// A weekly schedule with no day, or a rule with no text.
  scheduleIncomplete,

  /// A coding agent runs on a terminal, and none is chosen.
  terminalRequired,

  /// A coding agent's results go to a chat; Open WebUI refuses a channel.
  agentNeedsChat,
}

/// A scheduled task being created or edited.
///
/// An edit starts from the server's task and keeps it: the form sent back
/// carries the task's whole `data` (a terminal and any key this client does not
/// model included) and its `meta`, because the server overwrites both on
/// update. A schedule the user did not change is sent exactly as stored.
@immutable
final class AutomationDraft {
  const AutomationDraft({
    required this.name,
    required this.prompt,
    required this.modelId,
    required this.schedule,
    required this.target,
    required this.isActive,
    this.folderId,
    this.terminalId,
    this.terminalCwd,
    this.original,
  });

  /// A new task. The schedule is the caller's default, such as a time a few
  /// minutes ahead.
  factory AutomationDraft.create({required AutomationSchedule schedule}) =>
      AutomationDraft(
        name: '',
        prompt: '',
        modelId: '',
        schedule: schedule,
        target: const AutomationTarget.chat(),
        isActive: true,
      );

  /// An edit of [task], with every field as the server has it.
  factory AutomationDraft.edit(Automation task) => AutomationDraft(
    name: task.name,
    prompt: task.prompt,
    modelId: task.modelId,
    schedule: AutomationSchedule.parse(task.rrule),
    target: task.target,
    isActive: task.isActive,
    folderId: task.folderId,
    terminalId: _terminalText(task.terminal?['server_id']),
    terminalCwd: _terminalText(task.terminal?['cwd']),
    original: task,
  );

  final String name;
  final String prompt;
  final String modelId;
  final AutomationSchedule schedule;
  final AutomationTarget target;
  final bool isActive;
  final String? folderId;

  /// The server terminal the task runs with (its tools, and its agents when
  /// [modelId] is a coding agent's), or null for none.
  final String? terminalId;

  /// The folder on [terminalId] the task starts in, or null for the
  /// terminal's own.
  final String? terminalCwd;

  /// The task being edited, or null for a new one.
  final Automation? original;

  bool get isNew => original == null;

  AutomationDraft copyWith({
    String? name,
    String? prompt,
    String? modelId,
    AutomationSchedule? schedule,
    AutomationTarget? target,
    bool? isActive,
    String? folderId,
    bool clearFolder = false,
    String? terminalId,
    String? terminalCwd,
    bool clearTerminal = false,
  }) {
    // A channel result is not filed in a folder, as in Open WebUI's own form.
    final channelNow = target?.isChannel ?? false;
    return AutomationDraft(
      name: name ?? this.name,
      prompt: prompt ?? this.prompt,
      modelId: modelId ?? this.modelId,
      schedule: schedule ?? this.schedule,
      target: target ?? this.target,
      isActive: isActive ?? this.isActive,
      folderId: clearFolder || channelNow ? null : (folderId ?? this.folderId),
      terminalId: clearTerminal ? null : (terminalId ?? this.terminalId),
      terminalCwd: clearTerminal ? null : (terminalCwd ?? this.terminalCwd),
      original: original,
    );
  }

  /// Moves the task to terminal [id], or to none. The working folder
  /// belonged to the old terminal and goes with it, and a coding agent runs
  /// only on its own terminal, so one chosen from another is cleared.
  AutomationDraft withTerminal(String? id) {
    final agentTerminal = parseTerminalAgentModelId(modelId.trim())?.terminalId;
    final moved = id != terminalId;
    final next = id == null
        ? copyWith(clearTerminal: true)
        : moved
        ? copyWith(clearTerminal: true).copyWith(terminalId: id)
        : copyWith(terminalId: id);
    return agentTerminal != null && agentTerminal != id
        ? next.copyWith(modelId: '')
        : next;
  }

  /// Whether the draft differs from the task it started from. A new task is
  /// always a change.
  bool get isChanged {
    final task = original;
    if (task == null) return true;
    return name.trim() != task.name.trim() ||
        prompt.trim() != task.prompt.trim() ||
        modelId.trim() != task.modelId.trim() ||
        schedule != AutomationSchedule.parse(task.rrule) ||
        target != task.target ||
        isActive != task.isActive ||
        folderId != task.folderId ||
        terminalId != _terminalText(task.terminal?['server_id']) ||
        _cwd != _terminalText(task.terminal?['cwd']);
  }

  /// [terminalCwd] trimmed, or null when it holds nothing.
  String? get _cwd => _terminalText(terminalCwd);

  /// Whether [modelId] names a coding agent.
  bool get runsAgent => isTerminalAgentModelId(modelId.trim());

  /// New forms have a default schedule. Compare to that initial form when
  /// deciding whether closing it would discard an edit.
  bool editedFrom(AutomationDraft? start) {
    if (start == null) return isChanged;
    return name != start.name ||
        prompt != start.prompt ||
        modelId != start.modelId ||
        schedule != start.schedule ||
        target != start.target ||
        isActive != start.isActive ||
        folderId != start.folderId ||
        terminalId != start.terminalId ||
        _cwd != start._cwd;
  }

  /// An existing task run by webhook or by hand may stay unscheduled.
  bool get scheduleIncomplete => switch (schedule) {
    WeeklyAutomationSchedule(:final days) => !days.any(
      AutomationSchedule.weekdayCodes.contains,
    ),
    RawAutomationSchedule(:final rrule) =>
      rrule.trim().isEmpty && original?.rrule.isEmpty != true,
    _ => false,
  };

  /// What stops this draft from being saved. Each set is what the account can
  /// pick right now; null means the list could not be read, so that part is
  /// left to the server instead of being refused on a guess.
  List<AutomationDraftIssue> issues({
    Set<String>? modelIds,
    Set<String>? folderIds,
    Set<String>? channelIds,
  }) {
    final selectedChannel = target.channelId;
    final selectedFolder = folderId;
    return [
      if (name.trim().isEmpty) AutomationDraftIssue.nameRequired,
      // A task that runs code (Open WebUI 0.14.0) has no prompt.
      if (prompt.trim().isEmpty && original?.runsCode != true)
        AutomationDraftIssue.promptRequired,
      if (modelId.trim().isEmpty)
        AutomationDraftIssue.modelRequired
      else if (runsAgent && terminalId == null)
        AutomationDraftIssue.terminalRequired
      else if (modelIds != null && !modelIds.contains(modelId.trim()))
        AutomationDraftIssue.modelUnavailable,
      if (runsAgent && target.isChannel) AutomationDraftIssue.agentNeedsChat,
      if (target.isChannel && selectedChannel == null)
        AutomationDraftIssue.channelRequired
      else if (target.isChannel &&
          channelIds != null &&
          !channelIds.contains(selectedChannel))
        AutomationDraftIssue.channelUnavailable,
      if (!target.isChannel &&
          selectedFolder != null &&
          folderIds != null &&
          !folderIds.contains(selectedFolder))
        AutomationDraftIssue.folderUnavailable,
      if (scheduleIncomplete) AutomationDraftIssue.scheduleIncomplete,
    ];
  }

  /// The form to send. It is built on the task's own `data` and `meta`, so
  /// nothing the server holds that this draft does not edit is lost.
  ///
  /// `data` carries the task both ways: flat, as Open WebUI through 0.13.5
  /// reads it, and as `triggers` and `action`, as 0.14.0 does. Each reads
  /// its own keys and drops the rest.
  AutomationForm toForm() {
    final task = original;
    final rrule = _rrule(task);
    final action = <String, dynamic>{
      'type': 'prompt',
      // On Open WebUI 0.14.0 the task's own action, whose other keys (a code
      // action's code among them) stay as they are.
      if (task?.data['action'] case final Map<dynamic, dynamic> stored)
        ...stored.cast<String, dynamic>()
      else ...{
        'target': ?task?.data['target'],
        'machine': ?task?.terminal,
      },
      'prompt': prompt.trim(),
      'model_id': modelId.trim(),
    };
    final data = <String, dynamic>{
      ...?task?.data,
      'prompt': prompt.trim(),
      'model_id': modelId.trim(),
      'rrule': rrule,
      'triggers': _triggers(task, rrule),
      'action': action,
    };
    if (task == null || target != task.target) {
      final changed = target.isChannel
          ? <String, dynamic>{'type': 'channel', 'channel_id': target.channelId}
          : <String, dynamic>{'type': 'chat'};
      data['target'] = changed;
      action['target'] = changed;
    }
    final terminal = terminalId;
    final stored = task?.terminal;
    // Sent under both names: Open WebUI 0.13.5 reads `machine` before
    // `terminal`, and an older one reads only `terminal`.
    if (terminal == null) {
      data
        ..remove('terminal')
        ..remove('machine');
      action.remove('machine');
    } else if (stored == null ||
        terminal != _terminalText(stored['server_id']) ||
        _cwd != _terminalText(stored['cwd'])) {
      // Any other key the server keeps on the terminal stays with it.
      final config = <String, dynamic>{
        ...?stored,
        'server_id': terminal,
        'cwd': ?_cwd,
      }..removeWhere((key, _) => key == 'cwd' && _cwd == null);
      data
        ..['terminal'] = config
        ..['machine'] = config;
      action['machine'] = config;
    }
    return AutomationForm(
      name: name.trim(),
      folderId: target.isChannel ? null : folderId,
      data: data,
      meta: task?.meta,
      isActive: isActive,
      expiresAtNs: task?.expiresAtNs,
    );
  }

  /// The task's triggers with its first schedule set to [rrule]. Open WebUI
  /// 0.14.0 allows a webhook and further schedules, which stay as they are.
  static List<dynamic> _triggers(Automation? task, String rrule) {
    final stored = task?.data['triggers'];
    final triggers = <dynamic>[...(stored is List ? stored : const [])];
    final first = triggers.indexWhere(
      (trigger) => trigger is Map && trigger['type'] == 'schedule',
    );
    if (first >= 0) {
      triggers[first] = <String, dynamic>{
        ...(triggers[first] as Map).cast<String, dynamic>(),
        'rrule': rrule,
      };
    } else if (rrule.isNotEmpty) {
      triggers.insert(0, <String, dynamic>{'type': 'schedule', 'rrule': rrule});
    }
    return triggers;
  }

  /// The stored rule when the schedule was not changed, so a rule written in
  /// another order or spacing is not rewritten by an unrelated edit.
  String _rrule(Automation? task) {
    if (task != null && schedule == AutomationSchedule.parse(task.rrule)) {
      return task.rrule;
    }
    return schedule.toRrule();
  }
}

String? _terminalText(Object? value) {
  final text = value?.toString().trim();
  return text == null || text.isEmpty ? null : text;
}
