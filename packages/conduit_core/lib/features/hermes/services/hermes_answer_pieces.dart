import 'dart:math' show min;

import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_markdown/conduit_markdown.dart' show StepDefinitions;
import 'package:meta/meta.dart';

/// A text that a page draws by itself.
@immutable
final class HermesAnswerPiece {
  const HermesAnswerPiece(this.text, {this.brought = '', this.at = 0});

  /// What it says, with what was thought before it.
  final String text;

  /// The definitions it needs from other steps. They belong to its words, which
  /// begin [at], draw nothing, and are none of what the answer says.
  final String brought;
  final int at;

  /// The Markdown to draw, of the first [length] characters of [text] alone
  /// while more of it is still held back.
  String source([int? length]) {
    final shown = length == null || length >= text.length
        ? text
        : text.substring(0, length);
    return brought.isEmpty || shown.length < at
        ? shown
        : shown.replaceRange(at, at, brought);
  }

  @override
  bool operator ==(Object other) =>
      other is HermesAnswerPiece &&
      other.text == text &&
      other.brought == brought &&
      other.at == at;

  @override
  int get hashCode => Object.hash(text, brought, at);
}

/// What a page draws of a Hermes answer: a text for each of its steps, be they
/// one message, as while it is written, or one each, as Hermes stores them.
///
/// Markdown joins what two texts in a row begin and end with (two lists are one,
/// a code block left open takes all that follows), so the two would look
/// different. Cut here, they are the same.
///
/// Keep one for each answer on a page: while it is written, only its last step
/// is read again.
final class HermesAnswerPieces {
  final List<_Row> _rows = [];
  final StepDefinitions _definitions = StepDefinitions();

  /// Whether answers in chat [chatId] are cut at their steps.
  static bool cuts(String? chatId) =>
      chatId?.startsWith(kHermesSessionConversationIdPrefix) ?? false;

  /// The texts of each of [rows], the messages of one answer in chat [chatId],
  /// with what was thought where that is [shown]. A message that says nothing
  /// has none.
  ///
  /// The rows of a session of Hermes's alone are cut: an Open WebUI chat keeps
  /// the answer as one text for good. Any other row is one text, as
  /// [answerWithThoughts] gives it.
  List<List<HermesAnswerPiece>> of(
    List<ChatMessage> rows, {
    required String? chatId,
    required bool shown,
  }) {
    String asShown(
      String text,
      String? model, {
      required List<HermesThought> thoughts,
      required bool streaming,
    }) => answerWithThoughts(
      text,
      shown: shown,
      chatId: chatId,
      model: model,
      metadata: thoughts.isEmpty ? null : withHermesThoughts(null, thoughts),
      streaming: streaming,
    );

    if (!cuts(chatId)) {
      return [
        for (final row in rows)
          [
            if (asShown(
                  row.content,
                  row.model,
                  thoughts: hermesThoughtsOf(row.metadata),
                  streaming: row.isStreaming,
                )
                case final text when _says(text))
              HermesAnswerPiece(text),
          ],
      ];
    }

    if (_rows.length > rows.length) _rows.length = rows.length;
    for (final (index, row) in rows.indexed) {
      if (index == _rows.length) _rows.add(_Row());
      _rows[index].take(row);
    }
    final steps = [for (final row in _rows) ...row.steps];
    final brought = _definitions.bring([
      for (final step in steps) step.text,
    ], growing: steps.lastOrNull?.streaming ?? false);
    for (final (index, step) in steps.indexed) {
      if (step.piece case final piece?
          when step.drawnWithThoughts == shown &&
              piece.brought == brought[index]) {
        continue;
      }
      String words(String text, Iterable<HermesThought> thoughts) => asShown(
        text,
        step.model,
        thoughts: [...thoughts],
        streaming: step.streaming,
      );
      final text = words(step.text, step.thoughts);
      final before = words('', step.thoughts.where((it) => it.at == 0));
      step
        ..drawnWithThoughts = shown
        ..piece = HermesAnswerPiece(
          text,
          brought: brought[index],
          at: before.isEmpty ? 0 : min(before.length + 2, text.length),
        );
    }
    return [
      for (final row in _rows)
        [
          for (final step in row.steps)
            if (step.piece case final piece? when _says(piece.text)) piece,
        ],
    ];
  }
}

bool _says(String text) => text.trim().isNotEmpty;

/// A message, cut at its steps.
final class _Row {
  ChatMessage? _row;
  List<_Step> steps = const [];

  /// Whether the words of a new step are still to come.
  bool _awaitsWords = false;

  void take(ChatMessage row) {
    final before = _row;
    _row = row;
    if (before != null &&
        identical(before.metadata, row.metadata) &&
        before.isStreaming == row.isStreaming &&
        before.model == row.model &&
        identical(before.content, row.content)) {
      return;
    }
    // While it is written an answer with places only grows, or they change too.
    if (before != null &&
        steps.length > 1 &&
        before.isStreaming &&
        row.isStreaming &&
        before.model == row.model &&
        row.content.length >= before.content.length &&
        identical(
          before.metadata?[kHermesStepsKey],
          row.metadata?[kHermesStepsKey],
        ) &&
        identical(
          before.metadata?[kHermesThoughtsKey],
          row.metadata?[kHermesThoughtsKey],
        ) &&
        !_awaitsWords) {
      final last = steps.last;
      steps.last = _Step(
        row.model,
        row.content.substring(last.start),
        start: last.start,
        thoughts: last.thoughts,
        streaming: true,
      );
      return;
    }
    final earlier = steps;
    steps = _cut(row);
    final last = hermesStepsOf(row.metadata).lastOrNull ?? 0;
    _awaitsWords =
        !_says(steps.last.text) ||
        _wordsFrom(row.content, last) >= row.content.length;
    for (final (index, step) in steps.indexed) {
      final was = earlier.elementAtOrNull(index);
      if (was != null && was.isLike(step)) steps[index] = was;
    }
  }

  static List<_Step> _cut(ChatMessage row) {
    final text = row.content;
    final thoughts = hermesThoughtsOf(row.metadata);
    final cuts = <(int, int)>[
      for (final at in hermesStepsOf(row.metadata))
        ?_cutAt(text, at, thoughts.lastOrNull?.at ?? 0),
    ];
    final steps = <_Step>[];
    var from = _wordsFrom(text, 0);
    var thought = 0;
    for (var index = 0; index <= cuts.length; index++) {
      final isLast = index == cuts.length;
      final (end, next) = isLast ? (text.length, text.length) : cuts[index];
      // Two places can lie between the same words.
      if (!isLast && end < from) continue;
      final own = <HermesThought>[];
      // What was thought right behind a step's words led to the next one.
      for (
        ;
        thought < thoughts.length && (isLast || thoughts[thought].at < end);
        thought++
      ) {
        final (:at, text: thinking) = thoughts[thought];
        own.add((at: at > from ? at - from : 0, text: thinking));
      }
      steps.add(
        _Step(
          row.model,
          text.substring(from, end),
          start: from,
          thoughts: own,
          streaming: isLast && row.isStreaming,
        ),
      );
      from = next;
    }
    return steps;
  }

  /// Where the words before the place [at] end and those after it begin, if
  /// [text] has a blank line between them: Hermes puts one between two steps,
  /// and so a place without one is none. Without words after it there is a step
  /// only if something was thought in it ([lastThought]).
  static (int, int)? _cutAt(String text, int at, int lastThought) {
    if (at > text.length) return null;
    var end = at;
    while (end > 0 && _isSpace(text.codeUnitAt(end - 1))) {
      end--;
    }
    final next = _wordsFrom(text, at);
    if (end == 0) return null;
    if (next == text.length) {
      return lastThought < end ? null : (end, next);
    }
    var lines = 0;
    for (var index = end; index < next; index++) {
      if (text.codeUnitAt(index) == 0x0A) lines++;
    }
    return lines < 2 ? null : (end, next);
  }

  static int _wordsFrom(String text, int at) {
    while (at < text.length && _isSpace(text.codeUnitAt(at))) {
      at++;
    }
    return at;
  }

  static bool _isSpace(int unit) =>
      unit == 0x20 || unit == 0x0A || unit == 0x0D || unit == 0x09;
}

final class _Step {
  _Step(
    this.model,
    this.text, {
    required this.start,
    required this.thoughts,
    required this.streaming,
  });

  final String? model;
  final String text;

  /// Where it begins in its message.
  final int start;
  final List<HermesThought> thoughts;
  final bool streaming;

  HermesAnswerPiece? piece;
  bool? drawnWithThoughts;

  bool isLike(_Step other) =>
      streaming == other.streaming &&
      model == other.model &&
      start == other.start &&
      text == other.text &&
      thoughts.length == other.thoughts.length &&
      thoughts.indexed.every((it) => it.$2 == other.thoughts[it.$1]);
}
