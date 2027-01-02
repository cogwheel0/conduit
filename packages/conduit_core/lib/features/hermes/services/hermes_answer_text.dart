import 'dart:math' show max, min;

import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/semantic_message_builder.dart'
    show SemanticDetailsBlock, renderSemanticMessageBlocks;
import 'package:conduit_core/utils/sensitive_value_utils.dart';
import 'package:conduit_core/utils/unicode_prefix.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show
        endsWithHermesQuestion,
        fencedCodeBlocks,
        fencedCodeLines,
        readableHermesLines,
        spokenAroundPluginDrawings,
        withoutPluginDrawings;

/// Metadata key of what a Hermes agent thought on the way to its answer: a
/// list of `{at, text}`, [at] being the place in the message's own text.
///
/// It lies beside the text, which stays what Hermes wrote and stores.
const String kHermesThoughtsKey = 'hermesThoughts';

/// How much thinking one answer keeps.
const int kMaxHermesThoughtCharacters = 65536;

/// Keeps what an answer's agent thinks while it streams, and puts each thought
/// into the message once it is over: before the words, the tool or the end that
/// follows it. Until then the answer's status says that it thinks. It also puts
/// there where each step of the answer ends.
final class HermesThoughtRecorder {
  HermesThoughtRecorder({
    required Iterable<String> sensitiveValues,
    required void Function(ChatMessage Function(ChatMessage)) updateMessage,
  }) : _sensitiveValues = sensitiveValues,
       _updateMessage = updateMessage;

  final Iterable<String> _sensitiveValues;
  final void Function(ChatMessage Function(ChatMessage)) _updateMessage;
  final _open = StringBuffer();
  final _thoughts = <HermesThought>[];
  var _kept = 0;
  var _full = false;

  final _steps = <int>[];

  /// How much of the answer's text there is: where the open thought stands.
  var _written = 0;
  var _saidSomething = false;

  void think(String text) {
    // A little more than is kept: enough to see a secret at the limit whole,
    // and that there was more.
    final room =
        kMaxHermesThoughtCharacters +
        _longest(_sensitiveValues) +
        2 -
        _open.length;
    if (_full || text.isEmpty) return;
    _full = text.length > room;
    _open.write(takeUtf16Prefix(text, max(room, 0)));
  }

  void wrote(String text) {
    _written += text.length;
    _saidSomething = _saidSomething || text.trim().isNotEmpty;
  }

  /// A tool is done: the step that led to it is over, and what Hermes writes
  /// next begins the one after it. A step without words has no end of its own.
  void endStep() {
    if (!_saidSomething) return;
    _saidSomething = false;
    _steps.add(_written);
    _updateMessage(
      (message) => message.copyWith(
        metadata: withHermesSteps(message.metadata, _steps),
      ),
    );
  }

  /// Ends the open thought. Returns whether there was one.
  bool settle() {
    if (_open.isEmpty) return false;
    final text = _open.toString();
    _open.clear();
    _full = false;
    place(text, _written);
    return true;
  }

  /// Adds a thought that did not stream, at [at] or beside the last one.
  void place(String text, [int? at]) {
    final safe = safeHermesThought(
      text,
      _sensitiveValues,
      limit: kMaxHermesThoughtCharacters - _kept,
    );
    if (safe != null) {
      _kept += safe.length;
      final last = _thoughts.lastOrNull;
      final place = at ?? last?.at ?? 0;
      // With only tools between them, two thoughts stand at one place.
      if (last != null && last.at == place) {
        _thoughts.last = (at: place, text: '${last.text}\n\n$safe');
      } else {
        _thoughts.add((at: place, text: safe));
      }
    }
    _updateMessage(
      (message) => message.copyWith(
        metadata: safe == null
            ? message.metadata
            : withHermesThoughts(message.metadata, _thoughts),
        statusHistory: [
          for (final status in message.statusHistory)
            if (status.action != 'reasoning') status,
        ],
      ),
    );
  }
}

int _longest(Iterable<String> values) =>
    values.fold(0, (longest, value) => max(longest, value.length));

/// [text] as a thought is kept: without the connection's secrets, and no longer
/// than [limit]. Null when nothing is left to show.
///
/// The secrets go before the end is cut: one that lies across it would keep
/// its first half.
String? safeHermesThought(
  Object? text,
  Iterable<String> sensitiveValues, {
  int limit = kMaxHermesThoughtCharacters,
}) {
  if (text is! String || text.trim().isEmpty || limit <= 0) return null;
  final longest = _longest(sensitiveValues);
  final read = takeUtf16Prefix(text, limit + longest);
  var safe = redactSecretsAndCredentialLabels(
    read,
    sensitiveValues: sensitiveValues,
    keepParagraphs: true,
  );
  if (safe == null) return null;
  // What is read ends anywhere, in a secret too.
  if (read.length < text.length) {
    safe = takeUtf16Prefix(safe, max(safe.length - longest, 0));
  }
  safe = takeUtf16Prefix(safe, limit).trim();
  return safe.isEmpty ? null : safe;
}

typedef HermesThought = ({int at, String text});

/// The thoughts [metadata] holds ([kHermesThoughtsKey]), in their order.
List<HermesThought> hermesThoughtsOf(Map<String, dynamic>? metadata) => [
  if (metadata?[kHermesThoughtsKey] case final List<dynamic> stored)
    for (final entry in stored)
      if (entry case {'at': final int at, 'text': final String text}
          when at >= 0 && text.trim().isNotEmpty)
        (at: at, text: text),
];

/// [metadata] with [thoughts] in place of those it holds.
Map<String, dynamic> withHermesThoughts(
  Map<String, dynamic>? metadata,
  Iterable<HermesThought> thoughts,
) => {
  for (final MapEntry(:key, :value) in (metadata ?? const {}).entries)
    if (key != kHermesThoughtsKey) key: value,
  if (thoughts.isNotEmpty)
    kHermesThoughtsKey: [
      for (final thought in thoughts) {'at': thought.at, 'text': thought.text},
    ],
};

/// Metadata key of where the steps of a Hermes answer end: a list of places in
/// the message's own text, each behind the words that led to a tool.
///
/// Hermes stores each step as a message of its own, and so a page draws each as
/// a text of its own (`HermesAnswerPieces`) while they are one message here.
const String kHermesStepsKey = 'hermesSteps';

/// The places [metadata] holds ([kHermesStepsKey]), in their order.
List<int> hermesStepsOf(Map<String, dynamic>? metadata) => [
  if (metadata?[kHermesStepsKey] case final List<dynamic> stored)
    for (final at in stored)
      if (at is int && at > 0) at,
];

/// [metadata] with [steps] in place of those it holds.
Map<String, dynamic> withHermesSteps(
  Map<String, dynamic>? metadata,
  Iterable<int> steps,
) => {
  for (final MapEntry(:key, :value) in (metadata ?? const {}).entries)
    if (key != kHermesStepsKey) key: value,
  if (steps.isNotEmpty) kHermesStepsKey: [...steps],
};

/// [metadata] with the thoughts and the steps that [other] has.
Map<String, dynamic> withHermesPlacesOf(
  Map<String, dynamic>? metadata,
  Map<String, dynamic>? other,
) => withHermesSteps(
  withHermesThoughts(metadata, hermesThoughtsOf(other)),
  hermesStepsOf(other),
);

/// [message] with [content] in place of its text, as the end of an answer
/// corrects what streamed: each thought still before the words it led to, and
/// the end of each step that is still there.
ChatMessage withCorrectedText(ChatMessage message, String content) {
  final thoughts = hermesThoughtsOf(message.metadata);
  final steps = hermesStepsOf(message.metadata);
  var metadata = message.metadata;
  if (thoughts.isNotEmpty) {
    metadata = withHermesThoughts(
      metadata,
      _movedThoughts(thoughts, message.content, content),
    );
  }
  if (steps.isNotEmpty) {
    metadata = withHermesSteps(
      metadata,
      _movedSteps(steps, message.content, content),
    );
  }
  return message.copyWith(content: content, metadata: metadata);
}

/// Those of [steps] of [before] whose place in [after] is sure: the text up to
/// them is the same, or all that follows them.
List<int> _movedSteps(List<int> steps, String before, String after) {
  final (:start, :end) = _sameEnds(before, after);
  final moved = <int>[];
  for (final step in steps) {
    final int at;
    if (step <= start) {
      at = step;
    } else if (before.length - step <= end) {
      at = after.length - (before.length - step);
    } else {
      continue;
    }
    if (at > (moved.lastOrNull ?? 0)) moved.add(at);
  }
  return moved;
}

/// How much two texts have in common at their start, and after that at their
/// end.
({int start, int end}) _sameEnds(String before, String after) {
  final shorter = min(before.length, after.length);
  var start = 0;
  while (start < shorter && before[start] == after[start]) {
    start++;
  }
  var end = 0;
  while (end < shorter - start &&
      before[before.length - 1 - end] == after[after.length - 1 - end]) {
    end++;
  }
  return (start: start, end: end);
}

/// [thoughts] of [before] at their places in [after]: where the text around a
/// place is the same, else before the words that followed it, else before the
/// paragraph it was in. Never inside a word.
List<HermesThought> _movedThoughts(
  List<HermesThought> thoughts,
  String before,
  String after,
) {
  final (:start, :end) = _sameEnds(before, after);
  var from = 0;
  int moved(int at) {
    bool fits(int place) => place >= from && !_isInsideWord(after, place);
    if (at <= start && fits(at)) return at;
    final fromEnd = after.length - (before.length - at);
    // What followed the last thought may not have come before the end.
    final last = before.substring(at).trim().isEmpty;
    if (!last && before.length - at <= end && fits(fromEnd)) return fromEnd;
    final words = _nextWords.firstMatch(before.substring(at))?[1];
    if (words != null) {
      final found = after.indexOf(words, from);
      if (found >= 0 &&
          after.indexOf(words, found + 1) < 0 &&
          fits(found) &&
          !_isInsideWord(after, found + words.length)) {
        return found;
      }
    }
    final paragraphs = _paragraphs(before);
    final paragraph =
        paragraphs.lastIndexWhere((it) => it <= at) + (last ? 1 : 0);
    final places = _paragraphs(after);
    // Counted from the end where all that follows it is the same.
    final next = paragraphs.elementAtOrNull(paragraph + 1);
    final index = next != null && before.length - next <= end
        ? places.length - (paragraphs.length - paragraph)
        : min(paragraph, places.length - 1);
    return max(from, places[max(index, 0)]);
  }

  return [
    for (final thought in thoughts)
      (at: from = moved(min(thought.at, before.length)), text: thought.text),
  ];
}

/// The first words of a text, up to five of them on its first line.
final RegExp _nextWords = RegExp(r'^\s*(\S+(?:[ \t]+\S+){1,4})');

/// Where the paragraphs of [text] begin. A blank line in a code block begins
/// none.
List<int> _paragraphs(String text) {
  final starts = [0];
  final lines = text.split('\n');
  final fenced = fencedCodeLines(lines);
  var at = 0;
  for (final (index, line) in lines.indexed) {
    if (index > 0 &&
        line.trim().isNotEmpty &&
        lines[index - 1].trim().isEmpty &&
        !fenced[index - 1]) {
      starts.add(at);
    }
    at += line.length + 1;
  }
  return starts;
}

bool _isInsideWord(String text, int at) =>
    at > 0 &&
    at < text.length &&
    // Half a character.
    ((text.codeUnitAt(at) & 0xFC00) == 0xDC00 ||
        (_wordEnd.hasMatch(text.substring(max(at - 4, 0), at)) &&
            _wordStart.hasMatch(text.substring(at, min(at + 2, text.length)))));

final RegExp _wordEnd = RegExp(r"[\p{L}\p{M}\p{N}_]['’]?$", unicode: true);
final RegExp _wordStart = RegExp(r"^['’]?[\p{L}\p{M}\p{N}_]", unicode: true);

/// The rows Hermes stored one answer's [steps] in as one answer: their words,
/// and what was thought before each of them. `ends` are their places
/// ([kHermesStepsKey]).
({String content, List<HermesThought> thoughts, List<int> ends})
joinHermesSteps(List<ChatMessage> steps) {
  final content = StringBuffer();
  final ends = <int>[];
  final thoughts = <HermesThought>[];
  for (final step in steps) {
    final words = step.content.trim();
    final start = content.length;
    if (words.isNotEmpty) {
      if (start > 0) {
        ends.add(start);
        content.write('\n\n');
      }
      content.write(words);
    }
    thoughts.addAll([
      for (final thought in hermesThoughtsOf(step.metadata))
        (at: start, text: thought.text),
    ]);
  }
  return (content: content.toString(), thoughts: thoughts, ends: ends);
}

/// What an answer by [model] in chat [chatId] says, and nothing of what was
/// thought: for a notification, Copy, a voice. Hermes's lines for its own app's
/// widgets are readable ([readableHermesLines]) in its session, or in an answer
/// of its in another chat. The source of a plugin's drawing is none of them
/// ([withoutPluginDrawings]).
///
/// The message keeps what Hermes wrote, which is how a copy of it from the
/// server is known again.
String answerWordsAlone(
  String text, {
  required String? chatId,
  required String? model,
  bool streaming = false,
}) => withoutPluginDrawings(
  _readable(text, chatId: chatId, model: model, streaming: streaming),
  streaming: streaming,
);

/// [answerWordsAlone] for a call: an answer that was cut off within a plugin's
/// drawing ends before it.
String answerWordsToSpeak(
  String text, {
  required String? chatId,
  required String? model,
  bool streaming = false,
}) => spokenAroundPluginDrawings(
  _readable(text, chatId: chatId, model: model, streaming: streaming),
  streaming: streaming,
);

String _readable(
  String text, {
  required String? chatId,
  required String? model,
  bool streaming = false,
}) => isAnswerOfHermes(chatId, model)
    ? readableHermesLines(text, streaming: streaming)
    : text;

/// Whether an answer, as its backend wrote it, ends with a question that Hermes
/// wrote for its own app's widgets.
bool endsWithQuestionOfHermes(
  String text, {
  required String? chatId,
  required String? model,
}) => isAnswerOfHermes(chatId, model) && endsWithHermesQuestion(text);

/// Whether an answer by [model] in chat [chatId] is Hermes's.
bool isAnswerOfHermes(String? chatId, String? model) =>
    (chatId?.startsWith(kHermesSessionConversationIdPrefix) ?? false) ||
    (model?.startsWith(kHermesModelIdPrefix) ?? false);

/// The same with what Hermes thought where [metadata] places it, as any
/// backend's thinking stands in an answer: for a page that shows both. Whoever
/// wants the words takes [answerWordsAlone], before anything cuts the text.
///
/// The message keeps its thoughts also where they aren't [shown]
/// ([hermesThoughtsShown]).
String answerWithThoughts(
  String text, {
  required bool shown,
  required String? chatId,
  required String? model,
  Map<String, dynamic>? metadata,
  bool streaming = false,
}) {
  final thoughts = hermesThoughtsOf(metadata);
  if (!shown || thoughts.isEmpty || !isAnswerOfHermes(chatId, model)) {
    return _readable(text, chatId: chatId, model: model, streaming: streaming);
  }
  final page = StringBuffer();
  void add(String part) {
    if (part.trim().isEmpty) return;
    if (page.isNotEmpty) page.write('\n\n');
    page.write(page.isEmpty ? part : part.replaceFirst(_leadingLines, ''));
  }

  final placeFor = _placesIn(text, streaming: streaming);
  var from = 0;
  for (final thought in thoughts) {
    final at = placeFor(thought.at);
    // Its paragraph is still being written: the thought follows it.
    if (at == null) break;
    if (at > from) {
      add(readableHermesLines(text.substring(from, at)).trimRight());
      from = at;
    }
    add(
      renderSemanticMessageBlocks([
        SemanticDetailsBlock.reasoning(text: thought.text, done: true),
      ]),
    );
  }
  add(readableHermesLines(text.substring(from), streaming: streaming));
  return page.toString();
}

/// Where in [text] a thought from any place in it stands: before the next
/// paragraph, or at the end. So it is never in code, and splits no line. Null
/// while [text] is still [streaming] and that place isn't there yet.
int? Function(int at) _placesIn(String text, {required bool streaming}) {
  final starts = [
    for (final start in _paragraphs(text))
      // An indented one can be code, or belong to a list with code in it.
      if (start == 0 || !text.startsWith(_indent, start)) start,
  ];
  final endsInCode = fencedCodeBlocks(text.split('\n')).lastOrNull?.closed == false;
  return (at) {
    for (final start in starts) {
      if (start >= at) return start;
    }
    final isLast = at >= text.length || text.substring(at).trim().isEmpty;
    if (streaming && (endsInCode || !isLast)) return null;
    // After a block that never ends a thought would be code.
    return endsInCode ? starts.last : text.length;
  };
}

final RegExp _indent = RegExp(r'[ \t]');

final RegExp _leadingLines = RegExp(r'^\s*\n');

/// [message] of chat [chatId], its text and its versions' as
/// [answerWordsAlone] gives them; itself where that changes nothing.
ChatMessage withWordsAlone(ChatMessage message, String? chatId) =>
    _withAnswerText(
      message,
      (text, {model, metadata, streaming = false}) => answerWordsAlone(
        text,
        chatId: chatId,
        model: model,
        streaming: streaming,
      ),
    );

/// The same as [answerWithThoughts] gives them.
ChatMessage withThoughts(
  ChatMessage message,
  String? chatId, {
  required bool shown,
}) => _withAnswerText(
  message,
  // A version has no thoughts of its own.
  (text, {model, metadata, streaming = false}) => answerWithThoughts(
    text,
    chatId: chatId,
    model: model,
    shown: shown,
    metadata: metadata,
    streaming: streaming,
  ),
);

ChatMessage _withAnswerText(
  ChatMessage message,
  String Function(
    String text, {
    String? model,
    Map<String, dynamic>? metadata,
    bool streaming,
  })
  as,
) {
  if (message.role != 'assistant') return message;
  final text = as(
    message.content,
    model: message.model,
    metadata: message.metadata,
    streaming: message.isStreaming,
  );
  var changed = text != message.content;
  final versions = [
    for (final version in message.versions)
      if (as(version.content, model: version.model ?? message.model)
          case final text when text != version.content)
        version.copyWith(content: text)
      else
        version,
  ];
  changed |= versions.indexed.any(
    (it) => !identical(it.$2, message.versions[it.$1]),
  );
  return changed
      ? message.copyWith(content: text, versions: versions)
      : message;
}
