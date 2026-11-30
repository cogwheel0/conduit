import 'emoji_shortcode_table.dart';

/// The emoji Open WebUI shows for [shortcode] (`fire`, `+1`, `flag-us`), or
/// null when Open WebUI does not know it. Surrounding whitespace and colons
/// (`:fire:`) are ignored.
///
/// Open WebUI saves a folder's icon as one of these shortcodes and draws its
/// own image of the emoji; Conduit shows the system's glyph for it.
String? emojiForShortcode(String shortcode) {
  var name = shortcode.trim();
  if (name.length > 2 && name.startsWith(':') && name.endsWith(':')) {
    name = name.substring(1, name.length - 1);
  }
  final codePoints = _codePointsByShortcode[name];
  return codePoints == null ? null : _emojiFor(codePoints);
}

/// The shortcode Open WebUI names [emoji] with (its first, as its picker
/// saves it), or null for anything that is not one emoji it knows. A
/// variation selector (U+FE0F) on either side is ignored.
String? shortcodeForEmoji(String emoji) {
  final runes = emoji.trim().runes.where((r) => r != 0xFE0F).toList();
  if (runes.isEmpty) return null;
  final key = [for (final r in runes) r.toRadixString(16)].join('-');
  return _shortcodeByCodePoints[key];
}

/// Each emoji's code points (hex without leading zeros, joined by `-`,
/// without U+FE0F) mapped to its first shortcode.
final Map<String, String> _shortcodeByCodePoints = () {
  final map = <String, String>{};
  for (final entry in openWebUiEmojiShortcodeTable.split(';')) {
    final colon = entry.indexOf(':');
    final key = [
      for (final hex in entry.substring(0, colon).split('-'))
        if (int.parse(hex, radix: 16) case final rune when rune != 0xFE0F)
          rune.toRadixString(16),
    ].join('-');
    map.putIfAbsent(key, () => entry.substring(colon + 1).split(',').first);
  }
  return map;
}();

/// Every shortcode, read from [openWebUiEmojiShortcodeTable] when first
/// needed, mapped to its emoji's code points.
final Map<String, String> _codePointsByShortcode = () {
  final map = <String, String>{};
  for (final entry in openWebUiEmojiShortcodeTable.split(';')) {
    final colon = entry.indexOf(':');
    final codePoints = entry.substring(0, colon);
    for (final name in entry.substring(colon + 1).split(',')) {
      map[name] = codePoints;
    }
  }
  return map;
}();

String _emojiFor(String codePoints) {
  final runes = [
    for (final hex in codePoints.split('-')) int.parse(hex, radix: 16),
  ];
  // A lone symbol such as ❤ (2764) or ☀ (2600) is drawn as plain text
  // unless variation selector 16 asks for its emoji form. One that is
  // always an emoji ignores the selector.
  if (runes.length == 1) runes.add(0xFE0F);
  return String.fromCharCodes(runes);
}
