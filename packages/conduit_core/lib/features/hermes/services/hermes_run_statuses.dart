part of 'hermes_run_transport.dart';

/// Bounds all status rows introduced by one Hermes transport.
///
/// Tool invocations are admitted until the fixed row budget is exhausted.
/// Once admitted, their in-flight updates and terminal event still reach the
/// notifier. New invocations beyond the budget collapse into one already-done
/// summary so an omitted provider event can never leave a permanent shimmer.
final class _HermesStatusAccumulator {
  _HermesStatusAccumulator({
    required Iterable<String> sensitiveValues,
    required void Function(ChatStatusUpdate) appendStatus,
    required void Function(ChatMessage Function(ChatMessage)) updateMessage,
  }) : _appendStatus = appendStatus,
       _thoughts = HermesThoughtRecorder(
         sensitiveValues: sensitiveValues,
         updateMessage: updateMessage,
       ) {
    _reasoning = _HermesReasoningStatusAccumulator(
      sensitiveValues: sensitiveValues,
      appendStatus: _appendStatus,
    );
  }

  static const int _maxToolRows = kMaxHermesStatusRowsPerTurn - 2;
  static const String _overflowAction = 'hermes_tools_omitted';

  final void Function(ChatStatusUpdate) _appendStatus;
  final HermesThoughtRecorder _thoughts;
  late final _HermesReasoningStatusAccumulator _reasoning;
  final Map<String, ChatStatusUpdate> _pendingTools = {};
  final Map<String, ChatStatusUpdate> _lastCompletedTools = {};

  int _toolRows = 0;
  bool _reportedOverflow = false;

  void appendReasoning(String content) => _reasoning.append(content);

  /// Notes what [event] means for the agent's thinking, before it is shown.
  void observe(HermesRunEvent event) {
    switch (event) {
      case HermesReasoningDelta(:final content, terminal: true, :final at):
        settleThought();
        _thoughts.place(content, at);
      case HermesReasoningDelta(:final content):
        _thoughts.think(content);
      case HermesTokenDelta(:final content):
        settleThought();
        _thoughts.wrote(content);
      case HermesToolProgress(subagent: false, :final done):
        settleThought();
        if (done) _thoughts.endStep();
      case HermesRunDone() || HermesRunError():
        settleThought();
      default:
        break;
    }
  }

  /// The open thought is over: it stands in the answer, not in its status.
  void settleThought() {
    if (_thoughts.settle()) _reasoning.reset();
  }

  void appendStatus(ChatStatusUpdate update) {
    final action = update.action;
    if (action == null || !action.startsWith('hermes_tool_')) {
      _appendStatus(update);
      return;
    }

    final pending = _pendingTools[action];
    if (pending != null) {
      if (_toolUpdatesEquivalent(pending, update)) return;
      _appendStatus(update);
      if (update.done == true) {
        _pendingTools.remove(action);
        _lastCompletedTools[action] = update;
      } else {
        _pendingTools[action] = update;
      }
      return;
    }

    // Providers sometimes retransmit a terminal frame. Suppress only an exact
    // retransmission: the same named tool can be invoked repeatedly, and a
    // later terminal-only failure may carry a distinct result or error.
    final lastCompleted = _lastCompletedTools[action];
    if (update.done == true &&
        lastCompleted != null &&
        _toolUpdatesEquivalent(lastCompleted, update)) {
      return;
    }

    if (_toolRows >= _maxToolRows) {
      _reportOverflow();
      return;
    }

    _toolRows++;
    _appendStatus(update);
    if (update.done == true) {
      _lastCompletedTools[action] = update;
    } else {
      _pendingTools[action] = update;
    }
  }

  void _reportOverflow() {
    if (_reportedOverflow) return;
    _reportedOverflow = true;
    _appendStatus(
      const ChatStatusUpdate(
        action: _overflowAction,
        description: 'Additional Hermes tool activity omitted',
        done: true,
      ),
    );
  }

  bool _toolUpdatesEquivalent(
    ChatStatusUpdate previous,
    ChatStatusUpdate next,
  ) => previous == next;
}

/// Coalesces provider reasoning fragments into one bounded status description.
///
/// Hermes can emit a reasoning event per token. Letting every fragment become
/// a distinct status row makes the notifier repeatedly copy an ever-growing
/// history. Keeping only a bounded raw prefix also means hostile streams stop
/// causing UI mutations once the visible detail cannot change anymore.
final class _HermesReasoningStatusAccumulator {
  _HermesReasoningStatusAccumulator({
    required Iterable<String> sensitiveValues,
    required void Function(ChatStatusUpdate) appendStatus,
  }) : _sensitiveValues = sensitiveValues
           .where((value) => value.isNotEmpty)
           .toList(growable: false),
       _appendStatus = appendStatus;

  final List<String> _sensitiveValues;
  final void Function(ChatStatusUpdate) _appendStatus;
  final StringBuffer _rawDetail = StringBuffer();

  int _rawCharacters = 0;
  bool _sealed = false;
  String? _lastDescription;

  void reset() {
    _rawDetail.clear();
    _rawCharacters = 0;
    _sealed = false;
    _lastDescription = null;
  }

  void append(String content) {
    if (_sealed || content.isEmpty) return;

    var changed = false;
    for (final rune in content.runes) {
      if (_rawCharacters >= kMaxHermesStatusDetailCharacters) {
        _sealed = true;
        break;
      }
      _rawDetail.writeCharCode(rune);
      _rawCharacters++;
      changed = true;
    }
    if (_rawCharacters >= kMaxHermesStatusDetailCharacters) {
      _sealed = true;
    }
    if (!changed) return;

    // Do not expose a trailing fragment that could still become a configured
    // credential when the next provider delta arrives. Once the full value is
    // present, the normal sanitizer replaces it atomically.
    final visibleRaw = _withoutTrailingSensitivePrefix(_rawDetail.toString());
    final safeReasoning = _sanitizeHermesStatusDetail(
      visibleRaw,
      sensitiveValues: _sensitiveValues,
    );
    final description = safeReasoning == null
        ? 'Thinking…'
        : 'Thinking… $safeReasoning';
    if (description == _lastDescription) return;

    _lastDescription = description;
    _appendStatus(
      ChatStatusUpdate(
        action: 'reasoning',
        description: description,
        done: false,
      ),
    );
  }

  String _withoutTrailingSensitivePrefix(String raw) {
    var withheldCodeUnits = 0;
    for (final secret in _sensitiveValues) {
      final maxPrefixLength = min(secret.length - 1, raw.length);
      for (var length = maxPrefixLength; length > withheldCodeUnits; length--) {
        if (raw.endsWith(secret.substring(0, length))) {
          withheldCodeUnits = length;
          break;
        }
      }
    }
    return withheldCodeUnits == 0
        ? raw
        : raw.substring(0, raw.length - withheldCodeUnits);
  }
}
