import 'package:meta/meta.dart';

import 'message_blocks.dart';

/// The `<details>` types that show as one group when nothing comes between
/// them: Open WebUI 0.14's `GROUPABLE_DETAIL_TYPES` (`MarkdownTokens.svelte`).
const Set<String> groupableSectionTypes = {
  'tool_calls',
  'reasoning',
  'code_interpreter',
};

/// Whether a tool call waits on the user to allow or answer it. Open WebUI
/// keeps such a call in sight, so a closed group still shows it.
bool toolCallWaitsOnUser(String? status, {required bool done}) =>
    !done && const {'pending', 'queued', 'requires_approval'}.contains(status);

enum GroupSectionKind { reasoning, toolCall, codeInterpreter }

/// One reasoning, tool-call or code-interpreter section, as a group reads it.
@immutable
final class GroupSection {
  /// A finished reasoning section with nothing in it is not drawn, so it
  /// joins a run without counting toward a group.
  GroupSection.reasoning({
    required bool done,
    required bool pending,
    required bool hasBody,
  }) : kind = GroupSectionKind.reasoning,
       name = '',
       running = pending,
       waiting = false,
       failed = false,
       denied = false,
       counts = !done || hasBody;

  GroupSection.toolCall({
    required this.name,
    required bool done,
    required bool pending,
    String? status,
    bool isError = false,
  }) : kind = GroupSectionKind.toolCall,
       waiting = toolCallWaitsOnUser(status, done: done),
       running = pending && !toolCallWaitsOnUser(status, done: done),
       failed = isError && status != 'rejected',
       denied = status == 'rejected',
       counts = true;

  GroupSection.codeInterpreter({required bool pending})
    : kind = GroupSectionKind.codeInterpreter,
      name = '',
      running = pending,
      waiting = false,
      failed = false,
      denied = false,
      counts = true;

  final GroupSectionKind kind;

  /// A tool call's name, as written; empty otherwise.
  final String name;

  /// Still working: a spinner, not waiting on the user.
  final bool running;

  /// A tool call that waits on the user ([toolCallWaitsOnUser]).
  final bool waiting;

  /// A tool call that failed or returned an error.
  final bool failed;

  /// A tool call the user refused.
  final bool denied;

  /// Counts toward a group (see [sectionsFormGroup]).
  final bool counts;
}

/// The sections [block] holds that a group can take, in order (a tool-call
/// block holds one per call); null when it holds none, or is standalone, so
/// it ends a run.
List<GroupSection>? groupSectionsOf(MessageBlock block) => switch (block) {
  ReasoningMessageBlock(standalone: false) => [
    GroupSection.reasoning(
      done: block.done,
      pending: block.pending,
      hasBody: block.body.trim().isNotEmpty,
    ),
  ],
  ToolCallsMessageBlock(standalone: false, :final calls) => [
    for (final call in calls)
      GroupSection.toolCall(
        name: call.name,
        done: call.done,
        pending: call.pending,
        status: call.status,
        isError: call.isError,
      ),
  ],
  CodeInterpreterMessageBlock(standalone: false) => [
    GroupSection.codeInterpreter(pending: block.pending),
  ],
  _ => null,
};

/// Whether [run], sections with nothing between them, shows as one group:
/// Open WebUI's `getDisplayTokens` groups more than one; one on its own is
/// drawn as it is.
bool sectionsFormGroup(Iterable<GroupSection> run) {
  var counted = 0;
  for (final section in run) {
    if (section.counts && ++counted > 1) return true;
  }
  return false;
}

/// What a group's header says, after Open WebUI's
/// `ConsecutiveDetailsGroup.svelte`.
@immutable
final class SectionGroupSummary {
  const SectionGroupSummary._({
    required this.step,
    required this.tools,
    required this.analyses,
    required this.failed,
    required this.denied,
  });

  factory SectionGroupSummary.of(List<GroupSection> sections) {
    int? step;
    final tools = <String, int>{};
    var analyses = 0;
    var failed = 0;
    var denied = 0;
    for (var index = 0; index < sections.length; index++) {
      final section = sections[index];
      // Calls can run side by side; a model that has moved past its
      // reasoning or a run is no longer in it, whatever its flag says.
      if (section.running &&
          (section.kind == GroupSectionKind.toolCall ||
              index == sections.length - 1)) {
        step = index;
      }
      if (section.failed) failed++;
      if (section.denied) denied++;
      switch (section.kind) {
        case GroupSectionKind.toolCall when !section.waiting && !section.denied:
          tools.update(section.name.trim(), (n) => n + 1, ifAbsent: () => 1);
        case GroupSectionKind.codeInterpreter:
          analyses++;
        default:
      }
    }
    return SectionGroupSummary._(
      step: step,
      tools: [for (final e in tools.entries) (name: e.key, count: e.value)],
      analyses: analyses,
      failed: failed,
      denied: denied,
    );
  }

  /// The place among the group's sections of the last one still running,
  /// which the header names; null when none runs, and the header sums the
  /// group up instead. A reasoning section or a run is running only while
  /// it is the group's last section.
  final int? step;

  /// The tools called that ran or run (not waiting, not refused), by name
  /// in the order first called, each with how many times.
  final List<({String name, int count})> tools;

  /// Code-interpreter runs.
  final int analyses;

  /// Tool calls that failed.
  final int failed;

  /// Tool calls the user refused.
  final int denied;

  /// [tools] as one line, `web_search (2), fetch_url`, as Hermes's tool
  /// rows word theirs; a call with no name reads [unnamedTool].
  String toolsText({required String unnamedTool}) => tools
      .map((tool) {
        final name = tool.name.isEmpty ? unnamedTool : tool.name;
        return tool.count > 1 ? '$name (${tool.count})' : name;
      })
      .join(', ');
}
