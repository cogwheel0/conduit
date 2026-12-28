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
    case 'message.delta':
      final delta = value('delta').isNotEmpty ? value('delta') : value('text');
      if (delta.isNotEmpty) add(HermesTokenDelta(delta));
    case 'message.interim':
      if (event.payload['already_streamed'] != true) {
        final text = value('text');
        if (text.isNotEmpty) add(HermesTokenDelta(text));
      }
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
  String _approvalSummary(Map<Object?, Object?> payload) =>
      hermesSandboxApprovalSummary(
        payload,
        sensitiveValues: hermesSentSecrets(this),
      ) ??
      hermesApprovalSummary(payload);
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
