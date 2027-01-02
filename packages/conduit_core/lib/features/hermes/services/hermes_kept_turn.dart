import 'package:collection/collection.dart';

import '../../../models/chat_message.dart';
import '../models/hermes_inline_diff.dart';
import 'hermes_answer_text.dart';
import 'hermes_message_mapper.dart';
import 'hermes_tool_details.dart';

/// A turn sent from this device, with the answer as it came here: one message,
/// where Hermes's transcript holds a row for each step.
final class HermesKeptTurn {
  const HermesKeptTurn({
    required this.answer,
    required this.finished,
    this.holes = const [],
    this.rows = const <int>{},
    this.question,
    this.after = 0,
    this.askedSince = 0,
    this.sentAfter,
    this.at,
  });

  final ChatMessage answer;
  final bool finished;

  /// Where in [answer]'s words some did not come here. What is stored is the answer,
  /// once it has all that did.
  final List<int> holes;

  /// The rows Hermes stored the turn in, as its receipt names them; empty
  /// before the turn ends, and from a Hermes that names none.
  final Set<int> rows;

  /// What was asked, the last row the chat knew before it, and how often the
  /// same was asked between the two: the turn's place, without [rows].
  final ChatMessage? question;
  final int after;
  final int askedSince;

  /// The newest row Hermes had as it was asked, where that is known. [after] is
  /// only what this chat had read: rows between the two are another client's.
  final int? sentAfter;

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
  final goesOn = turns
      .where((turn) => _runsStill(messages, turn))
      .firstOrNull;
  if (goesOn != null) {
    final running = _running(goesOn);
    final joined = joinHermesKeptTurns(messages, [
      for (final turn in turns) identical(turn, goesOn) ? running : turn,
    ]);
    return (
      messages: [
        // It is the one that is written, not a step of it that is stored.
        for (final message in joined.messages)
          message.id != running.answer.id &&
                  isRestoredHermesDesktopRunningMessage(message)
              ? message.copyWith(
                  isStreaming: false,
                  metadata: {...?message.metadata}
                    ..remove(kHermesRestoredDesktopRunningMetadataKey),
                )
              : message,
      ],
      found: {
        for (final MapEntry(:key, :value) in joined.found.entries)
          identical(key, running) ? goesOn : key: value,
      },
    );
  }
  final found = <HermesKeptTurn, HermesFoundTurn>{};
  final taken = <int>{};
  final shown = <int, List<ChatMessage>>{};
  for (final turn in [
    ...turns.where((turn) => turn.rows.isNotEmpty),
    ...turns.where((turn) => turn.rows.isEmpty),
  ]) {
    final shownAt = _shownAt(messages, turn);
    final (:held, :whole) = _find(messages, turn);
    if (_hasHoles(turn) && !whole && shownAt == null) {
      // Not stored as far as it was heard: that stays, in its place.
      final asked = _askedIn(messages, turn).lastOrNull;
      if (asked != null) {
        final rows = _answerAround(messages, asked + 1, turn);
        for (final index in rows) {
          shown[index] = const [];
        }
        taken.addAll(rows);
        shown[asked] = [messages[asked], turn.answer];
        found[turn] = (answer: turn.answer, whole: false);
        continue;
      }
    }
    if (held.isEmpty || held.any(taken.contains)) {
      if (shownAt != null) {
        shown[shownAt] = [turn.answer];
        found[turn] = (answer: turn.answer, whole: false);
      }
      continue;
    }
    taken.addAll(held);
    final rows = [for (final index in held) messages[index]];
    final (:repeated, :answer) = _repeat(turn, rows);
    if (whole) {
      final stored = _withKept(
        rows,
        turn.answer,
        // One that says less may have failed here alone.
        failure:
            repeated.length == rows.length &&
            !_sameRows(held, _unheardEnd(messages, turn)),
      );
      if (shownAt != null) shown[shownAt] = const [];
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
        if (index == held.last && shownAt == null) answer,
      ];
    }
    if (shownAt != null) shown[shownAt] = [answer];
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

/// Where [messages] has the answer of [turn] as it was shown before, and no row
/// of Hermes's: it says nothing of what is stored, and stays in its place until
/// the turn is stored whole. A row without an id says something else, if it
/// can be told at all.
int? _shownAt(List<ChatMessage> messages, HermesKeptTurn turn) {
  final at = turn.at;
  return at != null &&
          hermesChatMessageRowId(messages[at]) == null &&
          (!turn.finished || messages[at].content == turn.answer.content)
      ? at
      : null;
}

/// The indices in [messages] of the rows of [turn], and whether they are the
/// whole of it.
({List<int> held, bool whole}) _find(
  List<ChatMessage> messages,
  HermesKeptTurn turn,
) {
  const none = (held: <int>[], whole: false);
  final unheard = _unheardEnd(messages, turn);
  final several = _isUnheard(turn) && _askedIn(messages, turn).length > 1;
  ({List<int> held, bool whole}) as(List<int> held) {
    final rows = [for (final index in held) messages[index]];
    return (
      held: held,
      whole:
          turn.finished &&
          (_sameRows(held, unheard) ||
              !several && _holdAll(rows, turn.answer)),
    );
  }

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
  if (turn.question == null) return none;
  bool isOwn(ChatMessage message) => _canBeAsked(message, turn, turn.after);

  final asked = [
    for (final (index, message) in messages.indexed)
      if (message.role == 'user') index,
  ];
  if (!turn.finished) {
    // One still running is the session's last.
    if (asked.isEmpty || !isOwn(messages[asked.last])) return none;
    return (held: _answerAround(messages, asked.last + 1, turn), whole: false);
  }
  if (unheard != null) return (held: unheard, whole: true);
  final place = asked
      .where((index) => isOwn(messages[index]))
      .elementAtOrNull(turn.askedSince);
  if (place == null) return none;
  final there = as(_answerAround(messages, place + 1, turn));
  if (there.held.isEmpty || there.whole) return there;
  final rows = [for (final index in there.held) messages[index]];
  // A row without a tool is an answer's end. Where ours goes on after it, that
  // is another client's answer to the same question.
  final ends =
      rows.last.statusHistory.any(_isTool) ||
      _Words(turn.answer.content).endsWith(rows.last.content);
  return ends && _repeat(turn, rows).repeated.length == rows.length
      ? there
      : none;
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
      if (i == turn.at && i != _shownAt(messages, turn) ||
          messages[i].role == 'assistant' &&
              messages[i].metadata?['archivedVariant'] != true &&
              (hermesChatMessageRowId(messages[i]) != null ||
                  !turn.finished &&
                      isRestoredHermesDesktopRunningPlaceholder(messages[i])))
        i,
  ];
}

/// Whether [message] can be the question of [turn]. A row up to [after] was there
/// before, and is an earlier turn's, whatever it asks.
bool _canBeAsked(ChatMessage message, HermesKeptTurn turn, int after) {
  final row = hermesChatMessageRowId(message);
  final earlier = row == null ? !turn.finished : row <= after;
  final question = turn.question;
  return message.role == 'user' &&
      !earlier &&
      question != null &&
      hermesSameQuestion(message, question);
}

/// Whether [turn], which broke off here, is what the session of [messages] runs at:
/// its question is the last one there, and has no answer to its end. A session can
/// still count as running for a while after that one is stored.
bool _runsStill(List<ChatMessage> messages, HermesKeptTurn turn) {
  if (!_brokeOff(turn) ||
      !isRestoredHermesDesktopRunningMessage(messages.lastOrNull)) {
    return false;
  }
  final asked = _askedIn(messages, turn);
  return asked.length == 1 &&
      asked.single ==
          messages.lastIndexWhere((message) => message.role == 'user') &&
      _unheardEnd(messages, turn) == null;
}

/// [turn] as one that is being written, though not here.
HermesKeptTurn _running(HermesKeptTurn turn) => HermesKeptTurn(
  answer: turn.answer.copyWith(
    error: null,
    isStreaming: true,
    metadata: {
      ...?turn.answer.metadata,
      kHermesRestoredDesktopRunningMetadataKey: true,
    },
  ),
  finished: false,
  rows: turn.rows,
  question: turn.question,
  after: turn.after,
  askedSince: turn.askedSince,
  sentAfter: turn.sentAfter,
  at: turn.at,
);

/// Whether [turn] broke off here, without its end being heard.
bool _brokeOff(HermesKeptTurn turn) =>
    turn.finished && (turn.answer.error?.turnMayHaveRun ?? false);

bool _hasHoles(HermesKeptTurn turn) => turn.finished && turn.holes.isNotEmpty;

/// Whether more of [turn], which is over here, can be stored than was heard.
bool _isUnheard(HermesKeptTurn turn) =>
    _hasHoles(turn) || _brokeOff(turn);

/// Where [messages] have a question that can be the one of [turn]. The first only,
/// where it is known what was there before.
List<int> _askedIn(List<ChatMessage> messages, HermesKeptTurn turn) {
  final after = turn.sentAfter;
  final asked = [
    for (final (index, message) in messages.indexed)
      if (_canBeAsked(message, turn, after ?? turn.after)) index,
  ];
  return after == null ? asked : asked.take(1).toList();
}

/// The rows of [turn], which broke off here without its end being heard, once
/// [messages] have that end: words, and no tool that more would follow. They are the
/// answer then. Null while they aren't there, or can't be told from another's.
///
/// After [HermesKeptTurn.sentAfter] the first such question is this turn's, whatever
/// words came here: they can have holes. Where that isn't known, another client may
/// have asked the same since the chat was read. Then only the one answer counts that
/// goes on from what was shown here, and with nothing shown yet, the only one.
List<int>? _unheardEnd(List<ChatMessage> messages, HermesKeptTurn turn) {
  if (!_isUnheard(turn)) return null;
  final asked = _askedIn(messages, turn);
  final known = turn.sentAfter != null;
  final shown =
      turn.answer.content.trim().isNotEmpty ||
      turn.answer.statusHistory.any(_isTool);
  if (!known && !shown && asked.length > 1) return null;
  final answers = [
    for (final index in asked)
      _answerAround(messages, index + 1, turn),
  ].where((held) {
    final rows = [for (final index in held) messages[index]];
    if (!shown) return true;
    if (_hasHoles(turn)) return _hasAllHeard(rows, turn);
    return known || _goesOnFrom(turn.answer, rows);
  }).toList();
  if (answers.length != 1) return null;
  final ended = _hasEnd([for (final index in answers.single) messages[index]]);
  return ended ? answers.single : null;
}

/// Whether [rows] have all that was heard of [turn], what lies between its holes in one
/// piece each: read too early, they don't reach as far yet.
bool _hasAllHeard(List<ChatMessage> rows, HermesKeptTurn turn) {
  String letters(String text) => text.replaceAll(RegExp(r'\s+'), '');
  final stored = letters(rows.map((row) => row.content).join());
  final words = turn.answer.content;
  final cuts = [
    0,
    for (final hole in turn.holes) hole.clamp(0, words.length),
    words.length,
  ]..sort();
  var from = 0;
  for (var i = 1; i < cuts.length; i++) {
    final piece = letters(words.substring(cuts[i - 1], cuts[i]));
    final at = stored.indexOf(piece, from);
    if (at < 0) return false;
    from = at + piece.length;
  }
  return _holdTools(rows, turn.answer);
}

/// Where [messages], a session's transcript, have [question], which was asked
/// [after] a row of it; -1 where they don't.
int hermesQuestionAt(
  List<ChatMessage> messages, {
  required ChatMessage question,
  required int after,
}) => messages.indexWhere(
  (message) =>
      message.role == 'user' &&
      (hermesChatMessageRowId(message) ?? 0) > after &&
      hermesSameQuestion(message, question),
);

/// The rows of the answer to [question] that [messages], a session's transcript, has
/// to its end. The question was asked [after] a row of it; another client may have
/// asked the same before. Null while the answer isn't there, or not to its end.
List<ChatMessage>? hermesAnswerHeard(
  List<ChatMessage> messages, {
  required ChatMessage question,
  required int after,
}) {
  final asked = hermesQuestionAt(messages, question: question, after: after);
  if (asked < 0) return null;
  final rows = [
    for (final message in messages.skip(asked + 1).takeWhile(
      (message) => message.role != 'user',
    ))
      if (message.role == 'assistant' &&
          hermesChatMessageRowId(message) != null)
        message,
  ];
  return _hasEnd(rows) ? rows : null;
}

/// Whether [messages], a session's transcript, end in an answer's words, and in no
/// question or tool that more would follow.
bool hermesRowsEndInWords(List<ChatMessage> messages) =>
    messages.lastOrNull?.role == 'assistant' && _hasEnd(messages);

/// Whether [rows] end in words, and in no tool that more would follow.
bool _hasEnd(List<ChatMessage> rows) {
  final last = rows.lastOrNull;
  return last != null &&
      last.content.trim().isNotEmpty &&
      !last.statusHistory.any(_isTool);
}

bool _sameRows(List<int> held, List<int>? end) =>
    end != null && const ListEquality<int>().equals(held, end);

/// Whether [rows] begin with what [answer] has, its last word cut or not.
bool _goesOnFrom(ChatMessage answer, List<ChatMessage> rows) =>
    _Words(
      [for (final row in rows) row.content].join('\n'),
    ).startsWith(answer.content) &&
    _holdTools(rows, answer);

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
  return _holdTools(rows, answer);
}

/// Whether [rows] hold the tools of [answer], in its order.
bool _holdTools(List<ChatMessage> rows, ChatMessage answer) {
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
      // A row without a time of its own is mapped to the first of the epoch.
      timestamp: last.timestamp.year > 1970 ? last.timestamp : answer.timestamp,
      attachmentIds: last.attachmentIds,
      files: files.isEmpty ? null : files,
      statusHistory: [
        for (final status in answer.statusHistory)
          if (!_isTool(status) && !isThere(status)) status,
        ...last.statusHistory,
      ],
      metadata: {
        // The places of its thoughts and steps are those in the text of all rows.
        ...?rows.length > 1
            ? withHermesPlacesOf(answer.metadata, null)
            : answer.metadata,
        ...?last.metadata,
      }..remove(kHermesRestoredDesktopRunningMetadataKey),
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
  return one == null || other == null || one == other;
}

/// What [tool] was called with ([hermesToolArgumentsItem]), null where it isn't
/// told.
String? _arguments(ChatStatusUpdate tool) => tool.items
    .where((item) => HermesToolDetail.of(item) == HermesToolDetail.arguments)
    .firstOrNull
    ?.snippet;

/// [tool] with the details [first] has, or those it lacks itself and [more]
/// has, and done if it [ended] there. What a failed one says is an error to its
/// stream and can be a result to its row: only one of the two is taken.
ChatStatusUpdate _withDetails(
  ChatStatusUpdate tool, {
  ChatStatusUpdate? first,
  ChatStatusUpdate? more,
  required bool ended,
}) {
  String? kind(ChatStatusItem item) =>
      HermesToolDetail.of(item) == HermesToolDetail.error
      ? HermesToolDetail.result.title
      : item.title;
  final others = first == null ? more!.items : tool.items;
  // A stored edit may only name its files, where its stream had their lines.
  final hasLines = others.any(
    (item) => isHermesInlineDiffItem(item) && !isHermesChangedPathsItem(item),
  );
  final own = [
    for (final item in first?.items ?? tool.items)
      if (!hasLines || !isHermesChangedPathsItem(item)) item,
  ];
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

bool _hasFile(ChatMessage message, Map<String, dynamic> file) =>
    (message.files ?? const <Map<String, dynamic>>[]).any(
      (own) => file['url'] is String
          ? own['url'] == file['url']
          : const DeepCollectionEquality().equals(own, file),
    );

final _space = RegExp(r'\s+');
final _letter = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// A text to find others in, any space between their words being alike.
final class _Words {
  _Words(String text) : _text = _spaced(text);

  final String _text;

  static String _spaced(String text) => text.trim().replaceAll(_space, ' ');

  int get length => _text.length;

  String from(int start) => _text.substring(start);

  bool startsWith(String text) => _text.startsWith(_spaced(text));

  bool endsWith(String text) => _text.endsWith(_spaced(text));

  /// Where [text] ends in this one, looked for from [from] on, or only
  /// [rightThere]; null where it isn't, or only within longer words.
  int? after(String text, int from, {bool rightThere = false}) {
    final wanted = _spaced(text);
    if (wanted.isEmpty) return from;
    bool cuts(int at) =>
        at > 0 &&
        at < _text.length &&
        _letter.hasMatch(_text[at - 1]) &&
        _letter.hasMatch(_text[at]);
    for (
      var at = _text.indexOf(wanted, from);
      at >= 0;
      at = _text.indexOf(wanted, at + 1)
    ) {
      if (rightThere && _text.substring(from, at).trim().isNotEmpty) {
        return null;
      }
      if (!cuts(at) && !cuts(at + wanted.length)) return at + wanted.length;
    }
    return null;
  }
}
