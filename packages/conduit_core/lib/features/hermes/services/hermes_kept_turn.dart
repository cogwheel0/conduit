import '../../../models/chat_message.dart';
import 'hermes_history_edit.dart' show kHermesRowIdMeta;
import 'hermes_message_mapper.dart';

/// A turn sent from this device, with the answer as it came here: one message,
/// where Hermes's transcript holds a row for each step.
final class HermesKeptTurn {
  const HermesKeptTurn({
    required this.answer,
    required this.finished,
    this.rows = const <int>{},
    this.question,
    this.after = 0,
    this.askedSince = 0,
  });

  final ChatMessage answer;
  final bool finished;

  /// The rows Hermes stored the turn in, as its receipt names them; empty
  /// before the turn ends, and from a Hermes that names none.
  final Set<int> rows;

  /// What was asked, the last row the chat knew before it, and how often the
  /// same was asked between the two: what tells the turn without [rows].
  final ChatMessage? question;
  final int after;
  final int askedSince;
}

/// [messages], a transcript as read or shown, with [turn] in it once: its
/// answer in the place of the rows that hold the same, or those rows alone
/// where a finished turn's say more. Null where [messages] don't hold the turn
/// (Hermes has not stored it yet), or a running one's rows say more than its
/// stream did. [at] is where the answer already stands, by its own id.
List<ChatMessage>? withHermesKeptTurn(
  List<ChatMessage> messages,
  HermesKeptTurn turn, {
  int? at,
}) {
  final held = _rowsOf(messages, turn, at);
  if (held.isEmpty) return null;
  final stored = [for (final index in held) messages[index]];
  if (!_saysAll(turn.answer, stored)) return turn.finished ? messages : null;
  // The last row of a turn still running is a step, not its answer.
  final row = turn.finished ? hermesChatMessageRowId(stored.last) : null;
  final answer = row == null || hermesChatMessageRowId(turn.answer) != null
      ? turn.answer
      : turn.answer.copyWith(
          metadata: {...?turn.answer.metadata, kHermesRowIdMeta: row},
        );
  final replaced = held.toSet();
  return [
    for (final (index, message) in messages.indexed)
      if (index == held.first)
        answer
      else if (!replaced.contains(index))
        message,
  ];
}

/// The indices in [messages] of the rows that hold [turn]'s answer.
List<int> _rowsOf(List<ChatMessage> messages, HermesKeptTurn turn, int? at) {
  if (turn.rows.isNotEmpty) {
    final named = [
      for (final (index, message) in messages.indexed)
        if (message.role == 'assistant' &&
            (index == at ||
                turn.rows.contains(hermesChatMessageRowId(message))))
          index,
    ];
    if (named.isNotEmpty) return named;
  }
  if (at != null) return _answerAround(messages, at, turn, at);
  final question = turn.question;
  if (question == null) return const [];
  final answers = <List<int>>[];
  for (final (asked, message) in messages.indexed) {
    if (message.role != 'user') continue;
    // One still running is the session's last.
    if (!turn.finished) answers.clear();
    final row = hermesChatMessageRowId(message);
    // A row the chat knew before is an earlier turn's, whatever it asks.
    final earlier = row == null ? !turn.finished : row <= turn.after;
    if (!earlier && hermesSameQuestion(message, question)) {
      answers.add(_answerAround(messages, asked + 1, turn, null));
    }
  }
  if (!turn.finished) return answers.firstOrNull ?? const [];
  // The same question may have been asked before: only the same answer says
  // that a finished one is this turn, or a longer one in the turn's own place.
  final said = _bare(turn.answer.content);
  String stored(List<int> answer) =>
      _bare([for (final i in answer) messages[i].content].join());
  for (final answer in answers.reversed) {
    if (stored(answer) == said) return answer;
  }
  final own = answers.elementAtOrNull(turn.askedSince);
  return own != null && said.isNotEmpty && stored(own).contains(said)
      ? own
      : const [];
}

/// The rows of the answer that [index] is in, up to the questions around it.
/// What a chat adds to its transcript is none of them (a decision's card, an
/// archived answer), but the stand-in for a running answer is.
List<int> _answerAround(
  List<ChatMessage> messages,
  int index,
  HermesKeptTurn turn,
  int? at,
) {
  var start = index;
  while (start > 0 && messages[start - 1].role != 'user') {
    start--;
  }
  return [
    for (var i = start; i < messages.length && messages[i].role != 'user'; i++)
      if (i == at ||
          messages[i].role == 'assistant' &&
              messages[i].metadata?['archivedVariant'] != true &&
              (hermesChatMessageRowId(messages[i]) != null ||
                  !turn.finished &&
                      isRestoredHermesDesktopRunningPlaceholder(messages[i])))
        i,
  ];
}

/// Whether [answer] says everything [rows] do: their words, their tools, their
/// pictures, and that the turn failed.
bool _saysAll(ChatMessage answer, List<ChatMessage> rows) {
  final words = _bare(answer.content);
  final tools = _tools([answer]);
  return rows.every(
        (row) =>
            words.contains(_bare(row.content)) &&
            (row.error == null || answer.error != null),
      ) &&
      rows.fold(0, (count, row) => count + (row.files?.length ?? 0)) <=
          (answer.files?.length ?? 0) &&
      _tools(rows).entries
          .every((tool) => (tools[tool.key] ?? 0) >= tool.value);
}

Map<String, int> _tools(List<ChatMessage> messages) {
  final counts = <String, int>{};
  for (final message in messages) {
    for (final status in message.statusHistory) {
      final action = status.action;
      if (action == null || !action.startsWith('hermes_tool_')) continue;
      counts[action] = (counts[action] ?? 0) + 1;
    }
  }
  return counts;
}

String _bare(String text) => text.replaceAll(RegExp(r'\s+'), '');
