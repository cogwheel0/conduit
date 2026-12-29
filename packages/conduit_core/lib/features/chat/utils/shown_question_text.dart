import 'package:conduit_core/features/chat/composer/composer_mentions.dart';
import 'package:conduit_markdown/conduit_markdown.dart' show NextInText;

/// An id or a name longer than this is none.
const int _longest = 300;

final RegExp _space = RegExp(r'\s');
final RegExp _lineEnd = RegExp(r'[\r\n]');

/// [content], a sent message's text, as it is drawn: the name in place of Open
/// WebUI's markup for each model or skill picked with `@` or `$`
/// (`ComposerMention.wireToken`: `<@M:gpt-4|GPT-4>`, `<$sk1|Tidy>`), whichever
/// backend the chat is with, since the app wrote it in all of them. The id is
/// read as Open WebUI's web client does (`mention-extension.ts`); a name is on
/// one line. Anything that is not exactly that markup stays as it was typed.
/// Editing and Copy take [content] itself, as Open WebUI's web client does.
///
/// In one pass: a pattern goes back over the rest of the text for each opening
/// without its end, and a pasted text can have thousands of those.
String shownQuestionText(String content) => _read(content).shown;

/// How many places are compared to find the names of an edited text again. A
/// pasted text can hold thousands that look like one.
const int _mostCompared = 200000;

/// [content] after an edit of it as it is drawn ([shownQuestionText]) to
/// [edited]: each name the edit left alone is Open WebUI's markup again,
/// however often the text was changed around it. As in the message box, a name
/// with something typed right behind it is none any more. An [edited] with
/// markup of its own is taken as it is: it was made from [content] itself.
String withEditedQuestionText(String content, String edited) {
  final (:shown, :mentions) = _read(content);
  if (edited == shown) return content;
  if (mentions.isEmpty || shownQuestionText(edited) != edited) return edited;
  final after = StringBuffer();
  var copied = 0;
  for (final (mention, at) in _foundAgain(mentions, shown, edited)) {
    final end = at + mention.end - mention.start;
    if (at < copied || !_endsAlike(shown, mention.end, edited, end)) continue;
    after
      ..write(edited.substring(copied, at))
      ..write(mention.wireToken);
    copied = end;
  }
  return (after..write(edited.substring(copied))).toString();
}

/// Which of [mentions] in [before] are in [after], and where: those of the text
/// both begin and end with, and between them the most that come in the same
/// order. Where that is too much to compare, those between are left out.
List<(ComposerMention, int)> _foundAgain(
  List<ComposerMention> mentions,
  String before,
  String after,
) {
  final shorter = before.length < after.length ? before.length : after.length;
  var head = 0;
  while (head < shorter && before[head] == after[head]) {
    head++;
  }
  var tail = 0;
  while (tail < shorter - head &&
      before[before.length - 1 - tail] == after[after.length - 1 - tail]) {
    tail++;
  }
  final grown = after.length - before.length;
  final starting = [
    for (final it in mentions)
      if (it.end <= head) (it, it.start),
  ];
  final ending = [
    for (final it in mentions)
      if (it.end > head && it.start >= before.length - tail)
        (it, it.start + grown),
  ];
  final between = mentions.sublist(
    starting.length,
    mentions.length - ending.length,
  );
  if (between.isEmpty) return [...starting, ...ending];

  // The changed part of each text: every name in it that was typed counts
  // among those of [before], or it would be taken for a picked one.
  final from = starting.lastOrNull?.$1.end ?? 0;
  final to = ending.firstOrNull;
  final signsBefore = _signs(before, from, to?.$1.start ?? before.length);
  final signsAfter = _signs(after, from, to?.$2 ?? after.length);
  if (signsBefore.length * signsAfter.length > _mostCompared) {
    return [...starting, ...ending];
  }
  final names = {
    for (final it in between) before.substring(it.start, it.end),
  }.toList()..sort((a, b) => b.length.compareTo(a.length));
  final picked = {for (final it in between) it.start: it};
  final was = <(String, ComposerMention?)>[];
  var passed = from;
  for (final at in signsBefore) {
    if (at < passed) continue;
    final mention = picked[at];
    final name = mention != null
        ? before.substring(mention.start, mention.end)
        : names.where((name) => before.startsWith(name, at)).firstOrNull;
    if (name == null) continue;
    was.add((name, mention));
    passed = at + name.length;
  }
  // How many can be found again from each place on.
  final best = [
    for (var i = 0; i <= was.length; i++) List.filled(signsAfter.length + 1, 0),
  ];
  bool same(int i, int j) {
    final ((name, mention), at) = (was[i], signsAfter[j]);
    return after.startsWith(name, at) &&
        (mention == null ||
            _endsAlike(before, mention.end, after, at + name.length));
  }

  // The next place behind name [i] at place [j]: a name can hold a sign.
  int behind(int i, int j) {
    final end = signsAfter[j] + was[i].$1.length;
    do {
      j++;
    } while (j < signsAfter.length && signsAfter[j] < end);
    return j;
  }

  for (var i = was.length - 1; i >= 0; i--) {
    for (var j = signsAfter.length - 1; j >= 0; j--) {
      final skipped = best[i + 1][j] > best[i][j + 1]
          ? best[i + 1][j]
          : best[i][j + 1];
      final paired = same(i, j) ? best[i + 1][behind(i, j)] + 1 : 0;
      best[i][j] = paired > skipped ? paired : skipped;
    }
  }
  final found = <(ComposerMention, int)>[];
  var (i, j) = (0, 0);
  while (i < was.length && j < signsAfter.length) {
    if (same(i, j) && best[i][j] == best[i + 1][behind(i, j)] + 1) {
      if (was[i].$2 case final mention?) found.add((mention, signsAfter[j]));
      j = behind(i, j);
      i++;
    } else if (best[i + 1][j] >= best[i][j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  return [...starting, ...found, ...ending];
}

/// Where a name can begin in [text] between [from] and [to].
List<int> _signs(String text, int from, int to) => [
  for (var at = from; at < to; at++)
    if (text[at] == '@' || text[at] == r'$') at,
];

/// Whether what follows the name ending at [end] in [text] is what followed it
/// before, or the space that ends a name.
bool _endsAlike(String before, int endBefore, String text, int end) =>
    end == text.length ||
    _space.hasMatch(text[end]) ||
    endBefore < before.length && before[endBefore] == text[end];

({String shown, List<ComposerMention> mentions}) _read(String content) {
  final mentions = <ComposerMention>[];
  var open = content.indexOf('<');
  if (open < 0) return (shown: content, mentions: mentions);
  final end = NextInText(content, '>');
  final bar = NextInText(content, '|');
  final space = NextInText(content, _space);
  final lineEnd = NextInText(content, _lineEnd);
  final shown = StringBuffer();
  var copied = 0;
  while (open >= 0) {
    final close = end.from(open);
    if (close == content.length) break;
    final id = switch (content[open + 1]) {
      r'$' => open + 2,
      '@' when _isKind(content, open + 2) => open + 4,
      _ => -1,
    };
    var next = open + 1;
    if (id > 0 && id < close) {
      final split = bar.from(id);
      final name = split + 1;
      if (split > id &&
          name < close &&
          split - id <= _longest &&
          close - name <= _longest &&
          space.from(id) > split &&
          lineEnd.from(name) > close) {
        final label = content.substring(name, close);
        if (label.trim().isNotEmpty) {
          final sign = content[open + 1];
          shown.write(content.substring(copied, open));
          final start = shown.length;
          shown
            ..write(sign)
            ..write(label);
          mentions.add(
            ComposerMention(
              start: start,
              end: shown.length,
              id: content.substring(id, split),
              label: label,
              idType: sign == '@' ? content[open + 2] : 'M',
              kind: sign == '@'
                  ? ComposerMentionKind.entity
                  : ComposerMentionKind.skill,
            ),
          );
          copied = next = close + 1;
        }
      }
    }
    open = content.indexOf('<', next);
  }
  if (copied == 0) return (shown: content, mentions: mentions);
  shown.write(content.substring(copied));
  return (shown: shown.toString(), mentions: mentions);
}

/// Whether [at] is a capital letter and a colon: the kind before an id.
bool _isKind(String text, int at) {
  if (at + 1 >= text.length || text[at + 1] != ':') return false;
  final unit = text.codeUnitAt(at);
  return unit >= 0x41 && unit <= 0x5A;
}
