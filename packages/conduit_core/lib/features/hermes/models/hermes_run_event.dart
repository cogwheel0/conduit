import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';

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
  const HermesReasoningDelta(this.content, {this.terminal = false, this.at});

  final String content;

  /// Whether this is the whole reasoning repeated by a terminal response,
  /// which duplicates any reasoning already streamed as deltas.
  final bool terminal;

  /// Where in the answer's text a [terminal] one belongs, when that is known.
  final int? at;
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

/// A command approval's text for its card: the command, else its
/// description, as sent (the run's approval sanitizer takes it from there).
/// A folder or site approval's text is `hermesSandboxApprovalText`'s.
String hermesApprovalSummary(Map<Object?, Object?> payload) {
  String text(Object? value) => value is String ? value.trim() : '';
  final command = text(payload['command']);
  return command.isNotEmpty ? command : text(payload['description']);
}

/// A folder's path or a site's name as an approval card shows it, the same
/// live and restored. What is approved is what is read, so nothing in it is
/// folded or trimmed. In order, on the whole name:
/// - each connection secret and each credential label's value
///   (`password=…`), found on the name itself, is `[REDACTED]`;
/// - every character that shows as nothing or as a blank other than a space
///   (general categories Cc, Cf, Cs, Zl, Zp, and Zs other than U+0020: the
///   controls, the bidi overrides, isolates and marks, the zero-width and
///   other spaces) is made visible: a C0 control or DEL by its Control
///   Pictures symbol (a line break ␊, a tab ␉), any other as `⟨U+2066⟩`;
/// - [dropSuffix], if the redacted name ends with it, is dropped (empty
///   when nothing but blanks would be left);
/// - past [maxCharacters] it is cut on a whole character and marked `…`
///   ([hermesApprovalBound]);
/// - with a space at either end, it is quoted.
String hermesApprovalSubjectText(
  String name, {
  Iterable<String> sensitiveValues = const [],
  int maxCharacters = kMaxHermesApprovalNameCharacters,
  String? dropSuffix,
}) => hermesApprovalSubject(
  name,
  sensitiveValues: sensitiveValues,
  maxCharacters: maxCharacters,
  dropSuffix: dropSuffix,
).text;

/// [hermesApprovalSubjectText], and how much of the name it leaves out.
HermesApprovalText hermesApprovalSubject(
  String name, {
  Iterable<String> sensitiveValues = const [],
  int maxCharacters = kMaxHermesApprovalNameCharacters,
  String? dropSuffix,
}) {
  // Secrets and labels found on the name itself and replaced as one, so
  // neither parts the other; neither cuts it: the only cut is the marked
  // one below. A suffix is dropped after, so a secret running into it is
  // matched whole first.
  var redacted =
      redactSecretsAndCredentialLabels(
        name,
        sensitiveValues: sensitiveValues,
        keepLines: true,
      ) ??
      '[REDACTED]';
  if (dropSuffix != null && redacted.endsWith(dropSuffix)) {
    redacted = redacted.substring(0, redacted.length - dropSuffix.length);
    if (redacted.trim().isEmpty) return (text: '', hidden: 0);
  }
  final (:text, :hidden) = hermesApprovalCut(
    hermesApprovalVisible(redacted),
    maxCharacters,
  );
  return (
    text: text.startsWith(' ') || text.endsWith(' ') ? '"$text"' : text,
    hidden: hidden,
  );
}

/// The longest folder or site name an approval card shows, in characters
/// as shown (a made-visible character counts as its marker): as long as a
/// path can be on Linux.
const int kMaxHermesApprovalNameCharacters = 4096;

/// [text] with each character that does not show made visible: a control as its
/// symbol, any other as `⟨U+…⟩`. With [keepLines] line breaks and tabs stay.
String hermesApprovalVisible(String text, {bool keepLines = false}) =>
    text.replaceAllMapped(_hiddenInApprovalName, (match) {
      final rune = match[0]!.runes.single;
      if (keepLines && (rune == 0x0A || rune == 0x09)) return match[0]!;
      if (rune < 0x20) return String.fromCharCode(0x2400 + rune);
      if (rune == 0x7F) return '\u2421';
      return '\u27E8U+${rune.toRadixString(16).toUpperCase().padLeft(4, '0')}\u27E9';
    });

final _hiddenInApprovalName = RegExp(
  r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]|(?! )\p{Zs}',
  unicode: true,
);

/// [text] cut to at most [limit] characters, marked `…` when cut, and never
/// inside a `[REDACTED]` or `⟨U+…⟩` marker (cut before it instead).
String hermesApprovalBound(String text, int limit) =>
    hermesApprovalCut(text, limit).text;

/// What an approval card shows, and how many characters of it the card leaves
/// out: it says so, as somebody allows what they can't read in full.
typedef HermesApprovalText = ({String text, int hidden});

/// Whether a part of [text], as an approval shows it, is hidden: by this app,
/// or by Hermes, whose marks these are (`agent/redact.py`): `***`, one with its
/// kind in brackets, or of a longer value its first six characters and its last
/// four (`abcdef...wxyz`).
bool hermesApprovalHidesPart(String? text) =>
    text != null && _hiddenPart.hasMatch(text);

final _hiddenPart = RegExp(
  r'\[redacted[^\]\n]*\]|«redacted[^»\n]*»|(?<!\*)\*{3}(?!\*)|'
  // Six characters from the start of a value and its last four. With a space in
  // them only right after the value's flag or name: words can have dots, too.
  r'''(?:(?<!\w|\.)(?!["'=:])[^\s"'.]\S{5}|'''
  r'''(?<=(?:-[\w-]+[ =]|\s-p|\w["']?[=:] ?)["']?)[\s\S]{6})\.\.\.'''
  // Nor do the dots a word ends with count, as in `"Building..."`.
  r'''(?!["']|\\n)[\s\S]{4}(?!(?<=\w)\.?\w)''',
  caseSensitive: false,
);

/// [hermesApprovalBound], and how much it cuts off.
HermesApprovalText hermesApprovalCut(String text, int limit) {
  final length = text.runes.length;
  if (length <= limit) return (text: text, hidden: 0);
  final runes = text.runes;
  var head = String.fromCharCodes(runes.take(limit - 1));
  for (final open in const ['[', '\u27E8']) {
    final at = head.lastIndexOf(open);
    final marker = at < 0 ? null : _approvalMarker.matchAsPrefix(text, at);
    if (marker != null && marker.end > head.length) {
      head = head.substring(0, at);
    }
  }
  return (text: '$head…', hidden: length - head.runes.length);
}

final _approvalMarker = RegExp(r'\[REDACTED\]|\u27E8U\+[0-9A-F]{4,6}\u27E9');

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

/// What the turn took, told as it ends and before [HermesRunDone]; not told
/// where Hermes does not say it.
final class HermesTurnUsage extends HermesRunEvent {
  const HermesTurnUsage({
    required this.inputTokens,
    required this.outputTokens,
    this.recentCallsTokensPerSecond,
  });

  /// Over all the turn's model calls.
  final int inputTokens;
  final int outputTokens;

  /// Hermes's own average over the last model calls, ten at most, the time its
  /// tools took left out. Some of them can be of earlier turns.
  final double? recentCallsTokensPerSecond;
}

/// The stored row of the turn's prompt (`messages.id`), as the Desktop
/// Gateway's receipt names it (`message.complete.persisted_turn`).
final class HermesPromptStored extends HermesRunEvent {
  const HermesPromptStored(this.rowId, {this.turnRowIds = const <int>{}});

  /// Told by [receipt], which names the prompt's row as [rowId].
  HermesPromptStored.of(this.rowId, Map<Object?, Object?> receipt)
    : turnRowIds = switch (receipt['row_ids']) {
        final List<Object?> rows => rows.whereType<int>().toSet(),
        _ => const <int>{},
      };

  final int rowId;

  /// Every row of the turn, where the receipt lists them.
  final Set<int> turnRowIds;
}

/// Whether the server that writes the answer can be reached. It goes on writing
/// either way.
final class HermesReach extends HermesRunEvent {
  const HermesReach({required this.reached});

  final bool reached;
}

/// Words of the answer are [missed] from here on, said while Hermes was out of reach, or
/// those last missed come now. While some are, only what Hermes stores is whole. Told at
/// once: a Stop hears no more events.
final class HermesWordsMissed extends HermesRunEvent {
  const HermesWordsMissed({required this.missed});

  final bool missed;
}

/// Text returned by a Desktop slash command that belongs back in the composer.
final class HermesComposerPrefill extends HermesRunEvent {
  const HermesComposerPrefill(this.text);

  final String text;
}

/// Shown when a Hermes restart interrupted a run (`run.interrupted`, or a run
/// whose outcome Conduit had to acknowledge as unknown).
const String kHermesRunInterruptedMessage =
    'Hermes restarted, so this run was interrupted.';

/// A terminal error reported by the run.
final class HermesRunError extends HermesRunEvent {
  const HermesRunError(
    this.message, {
    this.surface,
    this.before = '',
    this.code,
    this.cause,
  });

  /// A run that was interrupted, whatever Hermes says beside it: how far it got
  /// is open.
  const HermesRunError.interrupted({this.surface, this.before = ''})
    : message = kHermesRunInterruptedMessage,
      code = AnswerErrorCode.hermesUnsure,
      cause = null;

  /// A failure in Hermes' own [words] when it gave any, else in Conduit's.
  factory HermesRunError.said(
    String? words, {
    required String fallback,
    HermesErrorSurface? surface,
    String before = '',
  }) => words == null || words.isEmpty
      ? HermesRunError(
          fallback,
          code: AnswerErrorCode.serverProblem,
          surface: surface,
          before: before,
        )
      : HermesRunError(words, surface: surface, before: before);

  final String message;

  /// Why, when [message] is Conduit's own sentence; null for Hermes' words.
  /// Never told from the text, which a redaction can change.
  final AnswerErrorCode? code;

  /// What failed on the way to Hermes, when that is what [message] tells.
  final Object? cause;

  /// What broke, when Hermes classified the failure.
  final HermesErrorSurface? surface;

  /// What the agent had said before its last tool: it stays, where the copy of
  /// this error that streamed after it goes.
  final String before;
}

/// The stream is finished (`[DONE]`, `event: done`, or a terminal lifecycle).
final class HermesRunDone extends HermesRunEvent {
  const HermesRunDone();
}
