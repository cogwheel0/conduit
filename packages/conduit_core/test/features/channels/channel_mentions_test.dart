// Mentions in a channel's message, read alike by the text a reply quotes, the
// markdown a message is drawn from, and the alert of a channel set to
// mentions only.
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/channels/utils/channel_mentions.dart';
import 'package:conduit_core/features/notifications/services/notification_event_classifier.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

typedef _Mention = ({String kind, String id, String label});

/// What the markdown of a message draws: its text, and its mentions.
({String shown, List<_Mention> mentions}) _drawn(String text) {
  final nodes = md.Document(
    encodeHtml: false,
    withDefaultInlineSyntaxes: false,
    inlineSyntaxes: [MentionInlineSyntax()],
  ).parseInline(text);
  return (
    shown: nodes.map((node) => node.textContent).join(),
    mentions: [
      for (final node in nodes)
        if (node is md.Element)
          (
            kind: node.attributes['type']!,
            id: node.attributes['id']!,
            label: node.textContent.substring(1),
          ),
    ],
  );
}

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/channel_mentions.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  for (final entry in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    test('mentions: ${entry['name']}', () {
      final text = entry['text'] as String;
      final shown = entry['shown'] as String;
      check(stripMentions(text)).equals(shown);
      final drawn = _drawn(text);
      check(drawn.shown).equals(shown);
      check(drawn.mentions).deepEquals([
        for (final mention
            in (entry['mentions'] as List).cast<Map<String, dynamic>>())
          (
            kind: mention['kind'] as String,
            id: mention['id'] as String,
            label: mention['label'] as String,
          ),
      ]);
      check(
        shouldNotifyChannelMessage(isMuted: true, content: text, userId: 'u2'),
      ).equals(entry['alerts'] as bool);
    });
  }

  // The pattern this rule replaced ran to the end of the text at every opening.
  test('a long text of openings that nothing closes is left as it is', () {
    for (final opening in ['<@U:x|', '<@U:u2']) {
      final text = opening * (24000 ~/ opening.length);
      check(stripMentions(text)).equals(text);
      final drawn = _drawn(text);
      check(drawn.shown).equals(text);
      check(drawn.mentions).isEmpty();
      check(
        shouldNotifyChannelMessage(isMuted: true, content: text, userId: 'u2'),
      ).isFalse();
    }
  });

  test('the next place is looked for once, however often it is asked for', () {
    final close = _CountingPattern('>');
    final text = '${'<@U:x|' * 4000}>${'<@U:x|' * 4000}';
    final next = NextInText(text, close);
    for (var at = 0; at < text.length; at += 6) {
      check(next.from(at)).equals(at <= 24000 ? 24000 : text.length);
    }
    check(close.placesTried).isLessOrEqual(text.length + 1);
    // Asked out of order, it still answers for the place it is asked for.
    check(next.from(6)).equals(24000);
  });
}

/// [text] as a pattern that counts the places it is tried at.
final class _CountingPattern implements Pattern {
  _CountingPattern(this.text);

  final String text;
  int placesTried = 0;

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) =>
      throw UnsupportedError('Only tried at a place.');

  @override
  Match? matchAsPrefix(String string, [int start = 0]) {
    placesTried++;
    return text.matchAsPrefix(string, start);
  }
}
