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

/// [content] after an edit of it as it is drawn ([shownQuestionText]) to
/// [edited]: each name the edit left alone is Open WebUI's markup again,
/// wherever else and however often it was changed. As in the message box, a
/// name with something typed right behind it is none any more. An [edited] with
/// markup of its own is taken as it is: it was made from [content] itself.
String withEditedQuestionText(String content, String edited) {
  final (:shown, :mentions) = _read(content);
  if (edited == shown) return content;
  if (mentions.isEmpty || shownQuestionText(edited) != edited) return edited;
  final names = {
    for (final it in mentions) shown.substring(it.start, it.end),
  }.toList()..sort((a, b) => b.length.compareTo(a.length));
  final picked = {for (final it in mentions) it.start: it};
  final after = StringBuffer();
  var copied = 0;
  for (final (was, now) in _pairs(
    _namesIn(shown, names),
    _namesIn(edited, names),
    shown,
    edited,
  )) {
    final mention = picked[was.start];
    if (mention == null || !_endsAlike(shown, was.end, edited, now.end)) {
      continue;
    }
    after
      ..write(edited.substring(copied, now.start))
      ..write(mention.wireToken);
    copied = now.end;
  }
  return (after..write(edited.substring(copied))).toString();
}

typedef _Name = ({int start, int end, String text});

/// Where [names], the longest first, stand in [text].
List<_Name> _namesIn(String text, List<String> names) {
  final found = <_Name>[];
  var at = 0;
  while (at < text.length) {
    final unit = text[at];
    final name = unit == '@' || unit == r'$'
        ? names.where((name) => text.startsWith(name, at)).firstOrNull
        : null;
    if (name != null) found.add((start: at, end: at + name.length, text: name));
    at += name?.length ?? 1;
  }
  return found;
}

/// Which of the names [was] in [before] is which of [now] in [after]: those of
/// the text both begin and end with, and between them the most that come in the
/// same order.
List<(_Name, _Name)> _pairs(
  List<_Name> was,
  List<_Name> now,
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
  final pairs = <(_Name, _Name)>[];
  var first = 0;
  while (first < was.length &&
      first < now.length &&
      was[first].end <= head &&
      now[first].end <= head) {
    pairs.add((was[first], now[first]));
    first++;
  }
  final ending = <(_Name, _Name)>[];
  var lastWas = was.length;
  var lastNow = now.length;
  while (lastWas > first &&
      lastNow > first &&
      was[lastWas - 1].start >= before.length - tail &&
      now[lastNow - 1].start >= after.length - tail) {
    ending.add((was[--lastWas], now[--lastNow]));
  }
  // How many can be paired from each place on.
  final best = [
    for (var i = first; i <= lastWas; i++) List.filled(lastNow - first + 1, 0),
  ];
  for (var i = lastWas - 1; i >= first; i--) {
    for (var j = lastNow - 1; j >= first; j--) {
      final [row, below] = [best[i - first], best[i - first + 1]];
      final k = j - first;
      row[k] = was[i].text == now[j].text
          ? below[k + 1] + 1
          : below[k] > row[k + 1]
          ? below[k]
          : row[k + 1];
    }
  }
  var (i, j) = (first, first);
  while (i < lastWas && j < lastNow) {
    if (was[i].text == now[j].text) {
      pairs.add((was[i++], now[j++]));
    } else if (best[i - first + 1][j - first] >=
        best[i - first][j - first + 1]) {
      i++;
    } else {
      j++;
    }
  }
  return pairs..addAll(ending.reversed);
}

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
