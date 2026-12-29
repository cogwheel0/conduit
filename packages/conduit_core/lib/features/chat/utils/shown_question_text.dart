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
/// [edited]: each name the edit didn't touch is Open WebUI's markup again, as
/// in the message box. An [edited] with markup of its own is taken as it is: it
/// was made from [content] itself.
String withEditedQuestionText(String content, String edited) {
  final names = ComposerMentionTracker();
  final (:shown, :mentions) = _read(content);
  if (edited == shown) return content;
  if (mentions.isEmpty || shownQuestionText(edited) != edited) return edited;
  for (final it in mentions) {
    names.add(
      it.start,
      it.end,
      idType: it.idType,
      id: it.id,
      label: it.label,
      kind: it.kind,
    );
  }
  return (names..reconcile(shown, edited)).toWireFormat(edited);
}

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
