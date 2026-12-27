import 'dart:convert';

import 'package:collection/collection.dart';

import '../../../models/chat_message.dart';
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
    this.at,
  });

  final ChatMessage answer;
  final bool finished;

  /// The rows Hermes stored the turn in, as its receipt names them; empty
  /// before the turn ends, and from a Hermes that names none.
  final Set<int> rows;

  /// What was asked, the last row the chat knew before it, and how often the
  /// same was asked between the two: the turn's place, without [rows].
  final ChatMessage? question;
  final int after;
  final int askedSince;

  /// Where the answer already stands by its own id.
  final int? at;
}

/// A turn found in a transcript: its answer as it is now, and whether the
/// transcript has it to its end, so that nothing is to be kept of it.
typedef HermesFoundTurn = ({ChatMessage answer, bool whole});

/// [messages], a transcript as read or shown, with each of [turns] in it once,
/// and which of them were found there.
///
/// A turn is found by what is its own: the rows its receipt names, its answer's
/// id, or its place among the same questions, if the words there bear that out.
/// Only [messages] is searched, and a row is one turn's alone. The answer of a
/// turn that isn't found has to stay beside the others, which is the caller's
/// to do: shown twice is better than gone.
///
/// A finished turn that is there to its end is shown as Hermes stored it, with
/// what only the kept answer has (its id, its cost, a failure) on its last row.
/// Until then the kept answer is shown, last in its turn. It hides the rows it
/// is sure to repeat, and takes from them what they say more of a tool.
({List<ChatMessage> messages, Map<HermesKeptTurn, HermesFoundTurn> found})
joinHermesKeptTurns(List<ChatMessage> messages, List<HermesKeptTurn> turns) {
  final found = <HermesKeptTurn, HermesFoundTurn>{};
  final taken = <int>{};
  final shown = <int, List<ChatMessage>>{};
  for (final turn in [
    ...turns.where((turn) => turn.rows.isNotEmpty),
    ...turns.where((turn) => turn.rows.isEmpty),
  ]) {
    if (turn.at case final at?
        when turn.finished && _isShown(messages[at], turn.answer)) {
      found[turn] = (answer: turn.answer, whole: false);
      continue;
    }
    final (:held, :whole) = _find(messages, turn);
    if (held.isEmpty || held.any(taken.contains)) continue;
    taken.addAll(held);
    final rows = [for (final index in held) messages[index]];
    final (:repeated, :answer) = _repeat(turn, rows);
    if (whole) {
      final stored = _withKept(
        rows,
        turn.answer,
        // One that says less may have failed here alone.
        failure: repeated.length == rows.length,
      );
      for (final (place, index) in held.indexed) {
        shown[index] = [stored[place]];
      }
      found[turn] = (answer: stored.last, whole: true);
      continue;
    }
    for (final (place, index) in held.indexed) {
      final row = rows[place];
      shown[index] = [
        if (!repeated.contains(place))
          row.id == answer.id ? row.copyWith(id: '${row.id}-stored') : row,
        if (index == held.last) answer,
      ];
    }
    found[turn] = (answer: answer, whole: false);
  }
  if (found.isEmpty) return (messages: messages, found: found);
  return (
    messages: [
      for (final (index, message) in messages.indexed)
        ...shown[index] ?? [message],
    ],
    found: found,
  );
}

/// Whether [message] is [answer] itself, as it was shown before, and no row of
/// Hermes's: that says nothing of what is stored.
bool _isShown(ChatMessage message, ChatMessage answer) =>
    hermesChatMessageRowId(message) == null &&
    message.content == answer.content &&
    message.error == answer.error &&
    const ListEquality<ChatStatusUpdate>().equals(
      message.statusHistory,
      answer.statusHistory,
    );

/// The indices in [messages] of the rows of [turn], and whether they are the
/// whole of it.
({List<int> held, bool whole}) _find(
  List<ChatMessage> messages,
  HermesKeptTurn turn,
) {
  const none = (held: <int>[], whole: false);
  ({List<int> held, bool whole}) as(List<int> held) => (
    held: held,
    whole:
        turn.finished &&
        _holdAll([for (final index in held) messages[index]], turn.answer),
  );

  if (turn.rows.isNotEmpty) {
    final named = [
      for (final (index, message) in messages.indexed)
        if (message.role == 'assistant' &&
            turn.rows.contains(hermesChatMessageRowId(message)))
          index,
    ];
    if (named.isNotEmpty) {
      // Row ids only grow, and the last is stored last. A tool's row is no
      // message of its own.
      final end = turn.rows.max;
      final there = messages.any(
        (message) => (hermesChatMessageRowId(message) ?? 0) >= end,
      );
      return turn.finished && there ? (held: named, whole: true) : as(named);
    }
  }
  if (turn.at case final at?) return as(_answerAround(messages, at, turn));
  final question = turn.question;
  if (question == null) return none;
  bool isOwn(ChatMessage message) {
    final row = hermesChatMessageRowId(message);
    // A row the chat knew before is an earlier turn's, whatever it asks.
    final earlier = row == null ? !turn.finished : row <= turn.after;
    return !earlier && hermesSameQuestion(message, question);
  }

  final asked = [
    for (final (index, message) in messages.indexed)
      if (message.role == 'user') index,
  ];
  if (!turn.finished) {
    // One still running is the session's last.
    if (asked.isEmpty || !isOwn(messages[asked.last])) return none;
    return (held: _answerAround(messages, asked.last + 1, turn), whole: false);
  }
  final place = asked
      .where((index) => isOwn(messages[index]))
      .elementAtOrNull(turn.askedSince);
  if (place == null) return none;
  final there = as(_answerAround(messages, place + 1, turn));
  if (there.held.isEmpty || there.whole) return there;
  final rows = [for (final index in there.held) messages[index]];
  return _repeat(turn, rows).repeated.length == rows.length ? there : none;
}

/// The rows of the answer that [index] is in, up to the questions around it.
/// What a chat adds to its transcript is none of them (a decision's card, an
/// archived answer), but the stand-in for a running answer is.
List<int> _answerAround(
  List<ChatMessage> messages,
  int index,
  HermesKeptTurn turn,
) {
  var start = index;
  while (start > 0 && messages[start - 1].role != 'user') {
    start--;
  }
  return [
    for (var i = start; i < messages.length && messages[i].role != 'user'; i++)
      if (i == turn.at ||
          messages[i].role == 'assistant' &&
              messages[i].metadata?['archivedVariant'] != true &&
              (hermesChatMessageRowId(messages[i]) != null ||
                  !turn.finished &&
                      isRestoredHermesDesktopRunningPlaceholder(messages[i])))
        i,
  ];
}

/// Whether [rows] hold the words of [answer] and its tools, in its order. They
/// may hold more, also between what came here.
bool _holdAll(List<ChatMessage> rows, ChatMessage answer) {
  final all = [for (final row in rows) row.content].join('\n');
  if (_Words(all).after(answer.content, 0) == null) {
    final words = _Words(answer.content);
    var held = 0;
    for (final row in rows) {
      held =
          words.after(row.content, held, rightThere: true) ??
          (_Words(row.content).after(words.from(held), 0) == null
              ? held
              : words.length);
    }
    if (held < words.length) return false;
  }
  final tools = [for (final row in rows) ...row.statusHistory.where(_isTool)];
  var next = 0;
  for (final tool in answer.statusHistory.where(_isTool)) {
    final there = tools.indexWhere((stored) => _sameTool(stored, tool), next);
    if (there < 0) return false;
    next = there + 1;
  }
  return true;
}

/// The places in [rows] of those that the answer of [turn] says all of: their
/// words and their tools, in order and none of it for two of them, and their
/// files. With it that answer, its tools with the details of those rows.
///
/// In a running one a tool ends as its stream says, not its row: the event of
/// its end is still to come, and is told by finding the tool open.
({Set<int> repeated, ChatMessage answer}) _repeat(
  HermesKeptTurn turn,
  List<ChatMessage> rows,
) {
  final answer = turn.answer;
  final words = _Words(answer.content);
  final statuses = [...answer.statusHistory];
  final repeated = <int>{};
  var said = 0;
  var used = 0;
  for (final (place, row) in rows.indexed) {
    if (hermesChatMessageRowId(row) == null) {
      repeated.add(place);
      continue;
    }
    final end = words.after(row.content, said);
    if (end == null ||
        row.error != null && answer.error == null ||
        !(row.files ?? const []).every((file) => _hasFile(answer, file))) {
      continue;
    }
    var next = used;
    final tools = <int, ChatStatusUpdate>{};
    final all = row.statusHistory.where(_isTool).every((tool) {
      final there = statuses.indexWhere(
        (status) => _isTool(status) && _sameTool(status, tool),
        next,
      );
      if (there < 0) return false;
      tools[there] = _withDetails(
        statuses[there],
        first: tool,
        ended: turn.finished && tool.done == true,
      );
      next = there + 1;
      return true;
    });
    if (!all) continue;
    repeated.add(place);
    said = end;
    used = next;
    tools.forEach((index, tool) => statuses[index] = tool);
  }
  return (
    repeated: repeated,
    answer:
        const ListEquality<ChatStatusUpdate>().equals(
          statuses,
          answer.statusHistory,
        )
        ? answer
        : answer.copyWith(statusHistory: statuses),
  );
}

/// [rows], the whole of a turn, with what only [answer] has: what it knows of
/// their tools, and on the last row the rest, its [failure] too if asked.
List<ChatMessage> _withKept(
  List<ChatMessage> rows,
  ChatMessage answer, {
  required bool failure,
}) {
  final tools = answer.statusHistory.where(_isTool).toList();
  var next = 0;
  final stored = [
    for (final row in rows)
      row.copyWith(
        statusHistory: [
          for (final status in row.statusHistory)
            if (!_isTool(status))
              status
            else if (tools.indexWhere((tool) => _sameTool(status, tool), next)
                case final there when there >= 0)
              _withDetails(
                status,
                more: tools[there],
                ended: tools[(next = there + 1) - 1].done == true,
              )
            else
              status,
        ],
      ),
  ];
  final last = stored.removeLast();
  bool isThere(ChatStatusUpdate status) => rows.any(
    (row) => row.statusHistory.any(
      (there) =>
          there.action == status.action &&
          there.description == status.description,
    ),
  );
  final files = [
    ...?last.files,
    for (final file in answer.files ?? const <Map<String, dynamic>>[])
      if (!rows.any((row) => _hasFile(row, file))) file,
  ];
  return [
    ...stored,
    answer.copyWith(
      content: last.content,
      attachmentIds: last.attachmentIds,
      files: files.isEmpty ? null : files,
      statusHistory: [
        for (final status in answer.statusHistory)
          if (!_isTool(status) && !isThere(status)) status,
        ...last.statusHistory,
      ],
      metadata: {...?answer.metadata, ...?last.metadata},
      error: last.error ?? (failure ? answer.error : null),
    ),
  ];
}

bool _isTool(ChatStatusUpdate status) =>
    status.action?.startsWith('hermes_tool_') ?? false;

/// Whether [a] and [b] can be one use of a tool, told by its stream and by its
/// row: the same tool, and not with other arguments.
bool _sameTool(ChatStatusUpdate a, ChatStatusUpdate b) {
  if (a.action != b.action) return false;
  final (one, other) = (_arguments(a), _arguments(b));
  return one == null ||
      other == null ||
      const DeepCollectionEquality().equals(one, other) ||
      _beginsAs(one, other) ||
      _beginsAs(other, one);
}

/// Whether [other] begins as [shown] does, up to where a password or key was
/// taken out of [shown] for being shown: what follows there says nothing, as
/// more than the key can be gone. A row has it all.
bool _beginsAs(Object shown, Object other) {
  String written(Object arguments) =>
      arguments is String ? arguments : jsonEncode(arguments);
  final said = written(shown);
  final end = said.indexOf(_redacted);
  if (end < 0) return false;
  // `key="…` is shown as `key: `.
  const between = r'''[\s:="'\\]''';
  final before = said.substring(0, end);
  final told = before.replaceFirst(RegExp('$between+\$'), '');
  return written(
    other,
  ).startsWith(RegExp(RegExp.escape(told) + (told == before ? '' : between)));
}

/// What [tool] was called with, read from its JSON; text that is none stands
/// for itself. Null where it isn't told, or was cut short.
Object? _arguments(ChatStatusUpdate tool) {
  final text = tool.items
      .where((item) => item.title == 'Arguments')
      .firstOrNull
      ?.snippet;
  if (text == null || text.length >= 2048) return null;
  // A stream has any run of space as one.
  final said = text.replaceAll(_space, ' ');
  try {
    return jsonDecode(said);
  } on FormatException {
    return said;
  }
}

/// [tool] with the details [first] has, or those it lacks itself and [more]
/// has, and done if it [ended] there. What a failed one says is an error to its
/// stream and can be a result to its row: only one of the two is taken. What
/// [tool] has redacted stays so.
ChatStatusUpdate _withDetails(
  ChatStatusUpdate tool, {
  ChatStatusUpdate? first,
  ChatStatusUpdate? more,
  required bool ended,
}) {
  String? kind(ChatStatusItem item) =>
      item.title == 'Error' ? 'Result' : item.title;
  final redacted = {
    for (final item in tool.items)
      if (item.snippet?.contains(_redacted) ?? false) kind(item): item,
  };
  final own = [
    for (final item in first?.items ?? tool.items) redacted[kind(item)] ?? item,
  ];
  final others = first == null ? more!.items : tool.items;
  final kinds = own.map(kind).toSet();
  return tool.copyWith(
    items: [
      ...own,
      for (final item in others)
        if (!kinds.contains(kind(item))) item,
    ],
    done: tool.done == true || ended,
  );
}

/// What stands for a password or key in what is shown of a stream.
const _redacted = '[REDACTED]';

bool _hasFile(ChatMessage message, Map<String, dynamic> file) =>
    (message.files ?? const <Map<String, dynamic>>[]).any(
      (own) => file['url'] is String
          ? own['url'] == file['url']
          : const DeepCollectionEquality().equals(own, file),
    );

final _space = RegExp(r'\s+');
final _letter = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// A text to find others in, whatever space is between their words.
final class _Words {
  _Words(String text) {
    final bare = StringBuffer();
    for (final part in _space.allMatches(text)) {
      _add(bare, text, part.start);
      _read = part.end;
    }
    _add(bare, text, text.length);
    _bare = bare.toString();
  }

  late final String _bare;
  int _read = 0;

  /// Where a word begins after space.
  final _starts = <int>{};

  void _add(StringBuffer bare, String text, int end) {
    if (_read >= end) return;
    _starts.add(bare.length);
    bare.write(text.substring(_read, end));
  }

  int get length => _bare.length;

  String from(int start) => _bare.substring(start);

  /// Where [text] ends in this one, looked for from [from] on, or only
  /// [rightThere]; null where it isn't, or only within longer words.
  int? after(String text, int from, {bool rightThere = false}) {
    final bare = text.replaceAll(_space, '');
    if (bare.isEmpty) return from;
    bool cuts(int at) =>
        at > 0 &&
        at < _bare.length &&
        !_starts.contains(at) &&
        _letter.hasMatch(_bare[at - 1]) &&
        _letter.hasMatch(_bare[at]);
    for (
      var at = _bare.indexOf(bare, from);
      at >= 0;
      at = _bare.indexOf(bare, at + 1)
    ) {
      if (rightThere && at > from) return null;
      if (!cuts(at) && !cuts(at + bare.length)) return at + bare.length;
    }
    return null;
  }
}
