/// The folder icons the app offers: Open WebUI-compatible shortcode aliases,
/// saved as a folder's `meta.icon`, with the emoji and SF Symbol each draws
/// as, and what any other saved icon draws as. Shared by every host.
library;

import 'package:characters/characters.dart';
import 'package:conduit_core/utils/emoji_shortcodes.dart';

/// A curated server-compatible folder icon choice.
class FolderIconOption {
  const FolderIconOption({
    required this.alias,
    required this.emoji,
    required this.semanticLabel,
    required this.sfSymbol,
  });

  /// OpenWebUI-compatible shortcode alias saved on the folder model.
  final String alias;

  /// Emoji shown in Flutter for the alias.
  final String emoji;

  /// Accessibility label for assistive technologies.
  final String semanticLabel;

  /// SF Symbol used by native iOS pickers for this option.
  final String sfSymbol;
}

/// Common folder icon aliases that map cleanly to OpenWebUI shortcodes.
const List<FolderIconOption> folderIconOptions = <FolderIconOption>[
  FolderIconOption(
    alias: 'file_folder',
    emoji: '📁',
    semanticLabel: 'Folder',
    sfSymbol: 'folder',
  ),
  FolderIconOption(
    alias: 'open_file_folder',
    emoji: '📂',
    semanticLabel: 'Open folder',
    sfSymbol: 'folder.fill',
  ),
  FolderIconOption(
    alias: 'briefcase',
    emoji: '💼',
    semanticLabel: 'Briefcase',
    sfSymbol: 'briefcase',
  ),
  FolderIconOption(
    alias: 'books',
    emoji: '📚',
    semanticLabel: 'Books',
    sfSymbol: 'books.vertical',
  ),
  FolderIconOption(
    alias: 'memo',
    emoji: '📝',
    semanticLabel: 'Memo',
    sfSymbol: 'note.text',
  ),
  FolderIconOption(
    alias: 'card_index_dividers',
    emoji: '🗂️',
    semanticLabel: 'Dividers',
    sfSymbol: 'rectangle.stack',
  ),
  FolderIconOption(
    alias: 'hammer_and_wrench',
    emoji: '🛠️',
    semanticLabel: 'Tools',
    sfSymbol: 'wrench.and.screwdriver',
  ),
  FolderIconOption(
    alias: 'toolbox',
    emoji: '🧰',
    semanticLabel: 'Toolbox',
    sfSymbol: 'cube.box',
  ),
  FolderIconOption(
    alias: 'sparkles',
    emoji: '✨',
    semanticLabel: 'Sparkles',
    sfSymbol: 'sparkles',
  ),
  FolderIconOption(
    alias: 'brain',
    emoji: '🧠',
    semanticLabel: 'Brain',
    sfSymbol: 'brain.head.profile',
  ),
  FolderIconOption(
    alias: 'rocket',
    emoji: '🚀',
    semanticLabel: 'Rocket',
    sfSymbol: 'paperplane',
  ),
  FolderIconOption(
    alias: 'dart',
    emoji: '🎯',
    semanticLabel: 'Target',
    sfSymbol: 'target',
  ),
];

/// Trims a stored icon alias and treats empty strings as unset.
String? normalizeFolderIconAlias(String? alias) {
  if (alias == null) {
    return null;
  }
  final trimmed = alias.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// Returns the configured option for a saved icon alias, if known.
FolderIconOption? folderIconOptionForAlias(String? alias) {
  final normalized = normalizeFolderIconAlias(alias);
  if (normalized == null) {
    return null;
  }

  for (final option in folderIconOptions) {
    if (option.alias == normalized) {
      return option;
    }
  }
  return null;
}

/// One or more emoji, as typed or picked: a pictograph (with its
/// presentation selector, skin tone, tag sequence or ZWJ joins), a flag of
/// two regional indicators, or a keycap.
final RegExp _emojiSequence = RegExp(
  r'^(?:\p{Regional_Indicator}{2}'
  r'|[#*0-9]\uFE0F?\u20E3'
  r'|\p{Extended_Pictographic}[\uFE0F\p{Emoji_Modifier}]?[\u{E0020}-\u{E007F}]*'
  r'(?:\u200D\p{Extended_Pictographic}[\uFE0F\p{Emoji_Modifier}]?)*)+$',
  unicode: true,
);

bool _looksLikeRenderedGlyph(String value) =>
    _emojiSequence.hasMatch(value.trim());

/// The emoji drawn for a saved icon alias: a curated option's, any other
/// shortcode Open WebUI knows (a folder's icon chosen on the web, such as
/// `fire`), or a glyph saved as is. Null for no icon or an unknown name,
/// which show the platform folder icon.
String? folderIconEmoji(String? alias) {
  final normalized = normalizeFolderIconAlias(alias);
  if (normalized == null) {
    return null;
  }
  return folderIconOptionForAlias(normalized)?.emoji ??
      emojiForShortcode(normalized) ??
      (_looksLikeRenderedGlyph(normalized) ? normalized : null);
}

/// The last emoji in [typed], as one glyph: a flag, a skin tone or a joined
/// sequence counts whole. Null when there is none. A field for one emoji holds
/// it, so the rule runs in every UI's field (`folder_emoji.json`).
String? lastEmojiIn(String typed) {
  for (final glyph in typed.characters.toList().reversed) {
    if (_looksLikeRenderedGlyph(glyph)) return glyph;
  }
  return null;
}

/// What a folder's `meta.icon` holds for [emoji]: the name Open WebUI's picker
/// saves it under, or the glyph itself when it has none there (one with a skin
/// tone, or newer than its list), which the web shows as it is.
String folderIconForEmoji(String emoji) => shortcodeForEmoji(emoji) ?? emoji;

/// A saved icon alias that none of [folderIconOptions] is, but that still
/// draws an emoji (one chosen on the web), so an icon picker can offer it
/// as the folder's current choice. Null otherwise.
String? customFolderIconAlias(String? alias) {
  final normalized = normalizeFolderIconAlias(alias);
  if (normalized == null || folderIconOptionForAlias(normalized) != null) {
    return null;
  }
  return folderIconEmoji(normalized) == null ? null : normalized;
}

/// The label an icon picker gives [alias], a [customFolderIconAlias]: its
/// emoji, followed by the shortcode Open WebUI names it with, if any.
String customFolderIconLabel(String alias) {
  final emoji = folderIconEmoji(alias) ?? alias;
  return emoji == alias ? emoji : '$emoji $alias';
}
