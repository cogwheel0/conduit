import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/models/folder_icons.dart';
import 'package:test/test.dart';

void main() {
  test('every saved icon Open WebUI can show has an emoji', () {
    // One of the app's own choices.
    expect(folderIconEmoji('rocket'), '🚀');
    // Any other shortcode, as the web's picker saves it.
    expect(folderIconEmoji('fire'), '\u{1F525}\u{FE0F}');
    expect(folderIconEmoji(' fire '), '\u{1F525}\u{FE0F}');
    // A glyph saved as is, in any emoji sequence.
    for (final glyph in ['🦊', '👍🏽', '👩‍🚀', '🇳🇴', '1️⃣', '❤️']) {
      expect(folderIconEmoji(glyph), glyph);
    }
    // Nothing to draw: the platform folder symbol.
    expect(folderIconEmoji(null), isNull);
    expect(folderIconEmoji(''), isNull);
    for (final name in [
      'not_an_emoji',
      'not.an.emoji',
      'my folder',
      '🦊 fox',
    ]) {
      expect(folderIconEmoji(name), isNull, reason: name);
    }
  });

  test('only an icon outside the curated choices is offered as custom', () {
    expect(customFolderIconAlias('fire'), 'fire');
    expect(customFolderIconAlias('🦊'), '🦊');
    expect(customFolderIconAlias('rocket'), isNull);
    expect(customFolderIconAlias('not_an_emoji'), isNull);
    expect(customFolderIconAlias('not.an.emoji'), isNull);
    expect(customFolderIconAlias(null), isNull);
  });

  test('a custom icon is labelled with its emoji and shortcode', () {
    expect(customFolderIconLabel('fire'), '\u{1F525}\u{FE0F} fire');
    expect(customFolderIconLabel('🦊'), '🦊');
  });

  test('a field for one emoji holds the last one typed, whole', () {
    final cases = jsonDecode(
      File('test/fixtures/folder_emoji.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final {'typed': typed as String, 'emoji': emoji as String?}
        in (cases['last'] as List).cast<Map<String, dynamic>>()) {
      expect(lastEmojiIn(typed), emoji, reason: typed);
    }
  });

  test('an emoji is saved as the web\'s picker saves it, and draws again', () {
    for (final (emoji, saved) in [
      ('🔥', 'fire'),
      ('👍', '+1'),
      ('❤️', 'heart'),
      ('🇳🇴', 'flag-no'),
      ('🚀', 'rocket'),
      // It has no names for these.
      ('👍🏽', '👍🏽'),
      ('👩🏽‍🚀', '👩🏽‍🚀'),
    ]) {
      expect(folderIconForEmoji(emoji), saved);
      expect(
        folderIconEmoji(saved)!.replaceAll('\u{FE0F}', ''),
        emoji.replaceAll('\u{FE0F}', ''),
      );
    }
  });
}
