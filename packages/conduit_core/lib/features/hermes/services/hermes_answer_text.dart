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
    show readableHermesLines;

/// Metadata key of what a Hermes agent thought on the way to its answer: a
/// list of `{at, text}`, [at] being the place in the message's own text.
///
/// It lies beside the text, which stays what Hermes wrote and stores.
const String kHermesThoughtsKey = 'hermesThoughts';

/// How much thinking one answer keeps.
const int kMaxHermesThoughtCharacters = 65536;

/// Keeps what an answer's agent thinks while it streams, and puts each thought
/// into the message once it is over: before the words, the tool or the end that
/// follows it. Until then the answer's status says that it thinks.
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

  /// How much of the answer's text there is: where the open thought stands.
  var _written = 0;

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

  void wrote(String text) => _written += text.length;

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

/// [message] with [content] in place of its text, as the end of an answer
/// corrects what streamed, and each thought still before the words it led to.
ChatMessage withCorrectedText(ChatMessage message, String content) {
  final thoughts = hermesThoughtsOf(message.metadata);
  return message.copyWith(
    content: content,
    metadata: thoughts.isEmpty
        ? message.metadata
        : withHermesThoughts(
            message.metadata,
            _movedThoughts(thoughts, message.content, content),
          ),
  );
}

/// [thoughts] of [before] at their places in [after]: where the text around a
/// place is the same, else before the words that followed it, else before the
/// paragraph it was in. Never inside a word.
List<HermesThought> _movedThoughts(
  List<HermesThought> thoughts,
  String before,
  String after,
) {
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
  var from = 0;
  int moved(int at) {
    bool fits(int place) => place >= from && !_isInsideWord(after, place);
    if (at <= start && fits(at)) return at;
    final fromEnd = after.length - (before.length - at);
    // What followed the last thought may not have come before the end.
    final last = before.substring(at).trim().isEmpty;
    if (!last && before.length - at <= end && fits(fromEnd)) return fromEnd;
    final next = _nextWords.firstMatch(before.substring(at))?[1];
    if (next != null) {
      final found = after.indexOf(next, from);
      if (found >= 0 &&
          after.indexOf(next, found + 1) < 0 &&
          fits(found) &&
          !_isInsideWord(after, found + next.length)) {
        return found;
      }
    }
    final paragraph =
        _paragraphs(before).lastIndexWhere((it) => it <= at) + (last ? 1 : 0);
    final places = _paragraphs(after);
    return max(from, places[min(paragraph, places.length - 1)]);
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
  var line = 0;
  var fenced = false;
  var blank = false;
  for (final words in text.split('\n')) {
    final isFence = words.trimLeft().startsWith('```');
    if (blank && !fenced && words.trim().isNotEmpty) starts.add(line);
    blank = words.trim().isEmpty;
    if (isFence) fenced = !fenced;
    line += words.length + 1;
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
/// and what was thought before each of them.
({String content, List<HermesThought> thoughts}) joinHermesSteps(
  List<ChatMessage> steps,
) {
  final content = StringBuffer();
  final thoughts = <HermesThought>[];
  for (final step in steps) {
    final words = step.content.trim();
    final start = content.length;
    if (words.isNotEmpty) {
      if (start > 0) content.write('\n\n');
      content.write(words);
    }
    thoughts.addAll([
      for (final thought in hermesThoughtsOf(step.metadata))
        (at: start, text: thought.text),
    ]);
  }
  return (content: content.toString(), thoughts: thoughts);
}

/// [text] of an answer by [model] in chat [chatId], as the chat shows, copies
/// and speaks it: Hermes's lines for its own app's widgets readable
/// ([readableHermesLines]) in its session, or in an answer of its in another
/// chat, and what it thought where [metadata] places it, as any backend's
/// thinking stands in an answer. The message keeps what Hermes wrote, which is
/// how a copy of it from the server is known again.
String shownAnswerText(
  String text, {
  required String? chatId,
  required String? model,
  Map<String, dynamic>? metadata,
  bool streaming = false,
}) {
  if (!(chatId?.startsWith(kHermesSessionConversationIdPrefix) ?? false) &&
      !(model?.startsWith(kHermesModelIdPrefix) ?? false)) {
    return text;
  }
  final thoughts = hermesThoughtsOf(metadata);
  if (thoughts.isEmpty) return readableHermesLines(text, streaming: streaming);
  final shown = StringBuffer();
  void add(String part) {
    if (part.trim().isEmpty) return;
    if (shown.isNotEmpty) shown.write('\n\n');
    shown.write(shown.isEmpty ? part : part.replaceFirst(_leadingLines, ''));
  }

  var from = 0;
  for (final thought in thoughts) {
    final at = thought.at.clamp(from, text.length);
    add(readableHermesLines(text.substring(from, at)));
    add(
      renderSemanticMessageBlocks([
        SemanticDetailsBlock.reasoning(text: thought.text, done: true),
      ]),
    );
    from = at;
  }
  add(readableHermesLines(text.substring(from), streaming: streaming));
  return shown.toString();
}

final RegExp _leadingLines = RegExp(r'^\s*\n');

/// [message] of chat [chatId], its text and its versions' as [shownAnswerText]
/// gives them; itself where that changes nothing.
ChatMessage withShownText(ChatMessage message, String? chatId) {
  if (message.role != 'assistant') return message;
  final text = shownAnswerText(
    message.content,
    chatId: chatId,
    model: message.model,
    metadata: message.metadata,
    streaming: message.isStreaming,
  );
  var changed = text != message.content;
  final versions = [
    for (final version in message.versions)
      if (shownAnswerText(
            version.content,
            chatId: chatId,
            model: version.model ?? message.model,
          )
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
