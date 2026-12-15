import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/utils/unicode_prefix.dart';

/// Typed events emitted by the Hermes Agent runs stream
/// (`GET /v1/runs/{id}/events`) and the chat-completions
/// `hermes.tool.progress` custom event.
///
/// The Hermes runs API is young and its exact payload shapes vary across
/// versions, so [parseHermesRunFrame] decodes defensively and maps everything
/// it recognizes onto this small, render-focused set of events. Anything
/// unrecognized becomes a no-op rather than an error.
sealed class HermesRunEvent {
  const HermesRunEvent();
}

/// Identity announced by the OpenAI-compatible Responses stream.
final class HermesResponseCreated extends HermesRunEvent {
  const HermesResponseCreated(this.responseId);

  final String responseId;
}

/// Incremental assistant text (token delta).
final class HermesTokenDelta extends HermesRunEvent {
  const HermesTokenDelta(this.content);

  final String content;
}

/// Incremental reasoning/thinking text, when the agent exposes it.
final class HermesReasoningDelta extends HermesRunEvent {
  const HermesReasoningDelta(this.content, {this.terminal = false});

  final String content;

  /// Whether this is the whole reasoning repeated by a terminal response,
  /// which duplicates any reasoning already streamed as deltas.
  final bool terminal;
}

/// A tool the agent is running (started / progressing / completed).
///
/// [done] is false while the tool is in flight and true once it finishes, which
/// maps directly onto Conduit's `ChatStatusUpdate.done` rendering.
final class HermesToolProgress extends HermesRunEvent {
  const HermesToolProgress({
    required this.toolName,
    required this.done,
    this.detail,
    this.arguments,
    this.result,
    this.inlineDiff,
    this.subagent = false,
    this.failed = false,
  });

  /// Tool/toolset name, e.g. `terminal`, `web_search`, `file_edit`.
  final String toolName;

  /// A short human-readable description of what the tool is doing.
  final String? detail;
  final String? arguments;
  final String? result;
  final String? inlineDiff;
  final bool subagent;

  /// Whether the tool has finished (vs. just started / progressing).
  final bool done;

  /// Whether this terminal progress event reports a tool failure.
  final bool failed;
}

/// The run paused and is waiting for human approval before continuing.
final class HermesApprovalRequested extends HermesRunEvent {
  const HermesApprovalRequested({
    required this.approvalId,
    this.summary,
    this.choices = const <String>[],
    this.executionGeneration,
    this.raw = const {},
  });

  /// Identifier passed back to `POST /v1/runs/{id}/approval`. On Hermes
  /// v0.22.1+ this is the prompt's `prompt_id`.
  final String approvalId;

  /// Human-readable description of what is being approved.
  final String? summary;
  final List<String> choices;

  /// The session execution generation that owns the prompt. Present only on
  /// servers that require the exact `{request_id, execution_generation,
  /// choice}` approval body.
  final int? executionGeneration;

  /// The raw approval payload, preserved for forward-compatibility.
  final Map<String, dynamic> raw;
}

/// What a sandbox's approval asks for: a folder (`kind: access`, its
/// `path`, read or read-write) or a site (`kind: network`, its `host`).
/// Null for a command, and for a request that names no folder or site,
/// which Hermes's contract refuses.
({String kind, String subject, String? access})? hermesApprovalTarget(
  Map<Object?, Object?> payload,
) {
  // Untrimmed: `/srv/demo ` and `/srv/demo` can be two folders.
  String? text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;
  return switch (payload['kind']) {
    'access' => switch (text(payload['path'])) {
      final path? => (
        kind: 'access',
        subject: path,
        access: switch (payload['access']) {
          'read' || 'read_write' => payload['access'] as String,
          _ => null,
        },
      ),
      null => null,
    },
    'network' => switch (text(payload['host'])) {
      final host? => (kind: 'network', subject: host, access: null),
      null => null,
    },
    _ => null,
  };
}

/// An approval's text for its card: the command, else its description. A
/// folder or site request has neither: it is named by its path, or by its
/// site's label (else its host), as Hermes Desktop names it, shown exactly
/// ([hermesApprovalSubjectText]), with Hermes's one-line `risk` as a
/// paragraph under it. That text is final: no sanitizer may fold it again.
String hermesApprovalSummary(
  Map<Object?, Object?> payload, {
  Iterable<String> sensitiveValues = const [],
}) {
  String text(Object? value) => value is String ? value.trim() : '';
  final command = text(payload['command']);
  if (command.isNotEmpty) return command;
  final target = hermesApprovalTarget(payload);
  if (target == null) return text(payload['description']);
  final label = payload['label'];
  final name =
      target.kind == 'network' && label is String && label.trim().isNotEmpty
      ? label
      : target.subject;
  // Prose: one line, its secrets redacted.
  final risk = redactSensitiveValuesInUnicodePrefix(
    text(payload['risk']).replaceAll(RegExp(r'\s+'), ' '),
    sensitiveValues: sensitiveValues,
    maxVisibleScalars: 200,
  );
  return [
    hermesApprovalSubjectText(name, sensitiveValues: sensitiveValues),
    if (risk.isNotEmpty) risk,
  ].join('\n\n');
}

/// A folder's path or a site's name as an approval card shows it: exactly,
/// since what is approved is what is read. A connection secret in it is
/// `[REDACTED]`; a control character is shown by its Control Pictures
/// symbol (a line break as ␊, a tab as ␉); a blank or invisible character
/// other than a plain space as `⟨U+2003⟩`; a name with a space at either
/// end is quoted; one past 256 characters ends in `…`.
String hermesApprovalSubjectText(
  String name, {
  Iterable<String> sensitiveValues = const [],
}) {
  const limit = 256;
  final redacted = redactSensitiveValuesInUnicodePrefix(
    name,
    sensitiveValues: sensitiveValues,
    maxVisibleScalars: limit,
  );
  final shown = StringBuffer();
  for (final rune in redacted.runes) {
    if (rune < 0x20) {
      shown.writeCharCode(0x2400 + rune);
    } else if (rune == 0x7F) {
      shown.writeCharCode(0x2421);
    } else if (_hiddenInApprovalName(rune)) {
      shown.write(
        '\u27E8U+${rune.toRadixString(16).toUpperCase().padLeft(4, '0')}\u27E9',
      );
    } else {
      shown.writeCharCode(rune);
    }
  }
  var text = shown.toString();
  if (text.startsWith(' ') || text.endsWith(' ')) text = '"$text"';
  return name.runes.length > limit ? '$text…' : text;
}

/// A character that shows as nothing, or as a blank other than a space.
bool _hiddenInApprovalName(int rune) =>
    (rune >= 0x80 && rune <= 0x9F) ||
    rune == 0xA0 ||
    rune == 0xAD ||
    rune == 0x1680 ||
    (rune >= 0x2000 && rune <= 0x200F) ||
    (rune >= 0x2028 && rune <= 0x202F) ||
    (rune >= 0x205F && rune <= 0x206F) ||
    rune == 0x3000 ||
    rune == 0xFEFF;

/// An approval or clarify prompt was answered, timed out, or was withdrawn.
///
/// The card for [promptId] must close and never come back for this prompt.
final class HermesPromptSettled extends HermesRunEvent {
  const HermesPromptSettled({required this.promptId, required this.kind});

  final String promptId;

  /// `approval` or `clarify`.
  final String kind;
}

enum HermesDecisionKind { clarification, sudo, secret, mcpSetup }

/// The MCP connection actions Conduit's cards name, and so the only ones it
/// may approve. Hermes adds actions (1.0.1 added `disable` and `remove`); a
/// card for one not listed here can only be declined.
const kHermesNamedMcpActions = <String>{
  'authorize',
  'connect',
  'enable',
  'install',
  'reconnect',
};

/// A Desktop Gateway request that needs a structured user response.
final class HermesDecisionRequested extends HermesRunEvent {
  const HermesDecisionRequested({
    required this.kind,
    required this.requestId,
    this.prompt,
    this.raw = const {},
  });

  final HermesDecisionKind kind;
  final String requestId;
  final String? prompt;
  final Map<String, dynamic> raw;
}

/// A non-error note about how a run ended, such as a wrap-up after Hermes
/// ran out of steps. The answer so far is kept and shown with the note.
final class HermesRunNotice extends HermesRunEvent {
  const HermesRunNotice(this.message);

  final String message;
}

/// A lifecycle transition (created / completed / failed / cancelled / stopping).
final class HermesLifecycle extends HermesRunEvent {
  const HermesLifecycle(this.status);

  final String status;
}

/// The run's final/full output text (e.g. from `run.completed`). Used as a
/// fallback when no incremental deltas were streamed, so the message is never
/// left empty.
final class HermesFinalOutput extends HermesRunEvent {
  const HermesFinalOutput(this.text);

  final String text;
}

/// The stored row of the turn's prompt (`messages.id`), as the Desktop
/// Gateway's receipt names it (`message.complete.persisted_turn`).
final class HermesPromptStored extends HermesRunEvent {
  const HermesPromptStored(this.rowId);

  final int rowId;
}

/// Text returned by a Desktop slash command that belongs back in the composer.
final class HermesComposerPrefill extends HermesRunEvent {
  const HermesComposerPrefill(this.text);

  final String text;
}

/// A terminal error reported by the run.
final class HermesRunError extends HermesRunEvent {
  const HermesRunError(this.message, {this.surface});

  final String message;

  /// What broke, when Hermes classified the failure.
  final HermesErrorSurface? surface;
}

/// The stream is finished (`[DONE]`, `event: done`, or a terminal lifecycle).
final class HermesRunDone extends HermesRunEvent {
  const HermesRunDone();
}
