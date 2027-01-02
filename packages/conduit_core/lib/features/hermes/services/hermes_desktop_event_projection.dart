part of 'hermes_desktop_api_service.dart';

List<String> _desktopDecisionChoices(Object? value) {
  if (value is! Iterable) return const <String>[];
  return [
    for (final item in value.take(8))
      ?validateHermesBoundedString(item, maxCharacters: 80),
  ];
}

/// Drops the text a re-sent `message.delta` repeats. Hermes 0.23 numbers
/// each reply segment's text by `turn_id`, `segment` and `offset` (UTF-16
/// code units, as Dart counts them), and sends a segment again on a replay,
/// a superseded attempt or a second socket.
final class HermesDeltaSegments {
  final Map<String, int> _received = {};

  /// The part of [text] not received yet: all of it for a delta without
  /// positions, null when it repeats text already received.
  String? unseen({
    required Object? turnId,
    required Object? segment,
    required Object? offset,
    required String text,
  }) {
    if (turnId == null || segment is! int || offset is! int || offset < 0) {
      return text;
    }
    final key = '$turnId\u0000$segment';
    final received = _received[key] ?? 0;
    final end = offset + text.length;
    if (end <= received) return null;
    if (!_received.containsKey(key) && _received.length >= 256) {
      _received.remove(_received.keys.first);
    }
    _received[key] = end;
    return offset >= received ? text : text.substring(received - offset);
  }
}

/// A turn's answer as its events write it.
final class _HermesTurnAnswer {
  final _deltas = HermesDeltaSegments();
  final _segments = HermesAnswerSegments();
  Object? _segment;
  var _thought = false;
  var _completed = false;

  List<String> get parts => _segments.parts;

  /// Takes [event], a reply's text or a tool that ends the text before it.
  /// Returns whether it was text; [add] gets what of it is new.
  bool take(
    HermesDesktopEvent event, {
    required String Function(String key) value,
    required void Function(HermesRunEvent) add,
  }) {
    final payload = event.payload;
    switch (event.type) {
      case 'message.delta':
        final text = value('delta').isNotEmpty ? value('delta') : value('text');
        // A session authority closes a segment with a delta without text.
        if (text.isEmpty) _segments.seal();
        final segment = payload['segment'];
        final fresh = _deltas.unseen(
          turnId: payload['turn_id'],
          segment: segment,
          offset: payload['offset'],
          text: text,
        );
        if (fresh == null || fresh.isEmpty) return true;
        if (segment != _segment) _segments.seal();
        _segment = segment;
        _segments.add(fresh);
        add(HermesTokenDelta(fresh));
      case 'message.interim':
        if (payload['already_streamed'] == true) {
          _segments.seal();
        } else {
          final fresh = _segments.interim(value('text'));
          if (fresh.isNotEmpty) add(HermesTokenDelta(fresh));
        }
      case 'reasoning.delta':
        _thought = true;
        return false;
      case 'tool.start' || 'tool.generating':
        _segments.seal();
        return false;
      default:
        return false;
    }
    return true;
  }

  /// The last thought, which Hermes gives again at the end ([reasoning]), when
  /// it streamed none.
  HermesReasoningDelta? unheardThought(Object? reasoning) =>
      _thought || reasoning is! String || reasoning.trim().isEmpty
      ? null
      : HermesReasoningDelta(
          reasoning,
          terminal: true,
          at: _segments.sealed.length,
        );

  /// What stays of it when it ends with the copy of an error.
  String get beforeError => _segments.sealed.trimRight();

  /// The whole answer once Hermes ends it with [output]; null when there is
  /// nothing to settle. Hermes can go on writing in the same turn, so an end
  /// without text still settles what came after an earlier one.
  String? complete(String output) {
    if (output.isEmpty && !_completed) return null;
    _completed = true;
    final whole = _segments.complete(output);
    _segments.seal();
    return whole;
  }
}

/// Subagent states Hermes reports for a child that did not finish its task.
/// `interrupted` is a stop, not a failure.
const Set<String> _failedSubagentStatuses = {'failed', 'error', 'timeout'};

/// [value] of an event's payload as text: what holds others as JSON, as
/// Hermes's transcript has a tool's arguments and result.
String _desktopEventText(Object? value) =>
    value is Map || value is List ? jsonEncode(value) : '${value ?? ''}';

bool _projectHermesTurnEvent(
  HermesDesktopEvent event, {
  required void Function(HermesRunEvent) add,
  required String Function(String key) value,
  required String Function(Iterable<String> keys) firstValue,
}) {
  switch (event.type) {
    case 'thinking.delta':
      break;
    case 'reasoning.delta':
      final delta = value('delta').isNotEmpty ? value('delta') : value('text');
      if (delta.isNotEmpty) add(HermesReasoningDelta(delta));
    case 'tool.start':
    case 'tool.generating':
      add(
        HermesToolProgress(
          toolName: value('name').isEmpty ? 'tool' : value('name'),
          detail: value('detail'),
          arguments: firstValue(const ['args_text', 'args', 'arguments']),
          done: false,
        ),
      );
    case 'tool.progress':
      add(
        HermesToolProgress(
          toolName: value('name').isEmpty ? 'tool' : value('name'),
          detail: value('detail').isEmpty ? value('message') : value('detail'),
          done: false,
        ),
      );
    case 'tool.complete':
      final toolName = value('name').isEmpty ? 'tool' : value('name');
      // Older gateways may still name the failure in `error`.
      final failure = value('error').isNotEmpty
          ? value('error')
          : hermesToolFailure(toolName, event.payload['result']);
      add(
        HermesToolProgress(
          toolName: toolName,
          detail: failure ?? '',
          arguments: firstValue(const ['args_text', 'args', 'arguments']),
          result: firstValue(const ['result_text', 'result']),
          inlineDiff: value('inline_diff'),
          done: true,
          failed: failure != null,
        ),
      );
    case 'subagent.spawn_requested':
    case 'subagent.start':
    case 'subagent.thinking':
    case 'subagent.tool':
    case 'subagent.progress':
    case 'subagent.complete':
      final done = event.type == 'subagent.complete';
      final name = firstValue(const ['name', 'subagent_id']);
      add(
        HermesToolProgress(
          toolName: name.isEmpty ? 'subagent' : 'subagent: $name',
          detail: firstValue(const [
            'message',
            'preview',
            'summary',
            'text',
            'goal',
            'tool_preview',
            'tool_name',
            'result',
            'error',
          ]),
          result: done ? firstValue(const ['result', 'summary', 'text']) : null,
          subagent: true,
          done: done,
          failed:
              done &&
              (value('error').isNotEmpty ||
                  _failedSubagentStatuses.contains(
                    value('status').toLowerCase(),
                  )),
        ),
      );
    // Mixture of agents: the reference models' progress and answers, then
    // the aggregator, shown in the answer's reasoning as Hermes Desktop
    // shows them; the aggregator's reply streams as the answer.
    case 'moa.progress':
      final done = event.payload['refs_done'];
      final total = event.payload['refs_total'];
      if (done is int && total is int) {
        final label = value('label');
        add(
          HermesReasoningDelta(
            '◇ MoA refs $done/$total${label.isEmpty ? '' : ' — $label'}\n',
          ),
        );
      }
    case 'moa.phase':
      if (value('phase') == 'aggregator') {
        add(const HermesReasoningDelta('◇ MoA aggregating…\n'));
      }
    case 'moa.reference':
      final label = value('label').isEmpty ? 'reference' : value('label');
      final index = event.payload['index'];
      final count = event.payload['count'];
      final header = index is int && count is int && index > 0
          ? '◇ Reference $index/$count — $label'
          : '◇ Reference — $label';
      add(HermesReasoningDelta('$header\n${value('text')}\n\n'));
    case 'moa.aggregating':
      break;
    case 'review.summary':
      add(
        HermesToolProgress(
          toolName: 'review',
          detail: value('text').isEmpty ? value('summary') : value('text'),
          done: true,
          failed: false,
        ),
      );
    default:
      return false;
  }
  return true;
}

extension _HermesApprovalText on HermesDesktopApiService {
  /// An approval's text for its card and its saved record: a folder or site
  /// approval's final text, with the connection's secrets redacted before it
  /// is cut; a command approval's command, which the run sanitizes.
  HermesApprovalText _approvalText(Map<Object?, Object?> payload) =>
      hermesSandboxApprovalText(
        payload,
        sensitiveValues: hermesSentSecrets(this),
      ) ??
      (text: hermesApprovalSummary(payload), hidden: 0);

  String? _storedIdForRuntime(String? runtimeId) {
    if (runtimeId == null) return null;
    for (final entry in _bindings.entries) {
      if (entry.value.runtimeId == runtimeId) return entry.value.storedId;
    }
    return null;
  }

  /// A clarify question's text, or a locked answer, redacted whole before
  /// the form is parsed, which shortens it.
  String? _redactClarifyText(String text) =>
      hermesRedactPendingDecisionText(text, hermesSentSecrets(this));
}

/// Writes a pending decision down without waiting for it. The store refuses
/// writes while the app signs out, and a write can fail outright; started
/// from an event handler, nothing would catch either. Only the error's type
/// is logged: a decision's prompt may hold what the user typed.
void _persistPendingQuietly(Future<void> write) {
  unawaited(
    write.catchError((Object error) {
      DebugLogger.warning(
        'pending-decision-write-failed',
        scope: 'hermes/desktop',
        data: {'error': error.runtimeType.toString()},
      );
    }),
  );
}
