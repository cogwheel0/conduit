import 'package:conduit_core/features/chat/views/code_block.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../../theme/bold_text.dart';
import '../../../theme/color_tokens.dart';
import '../../../theme/theme_extensions.dart';

/// Typeface and syntax colours for code in replies.
///
/// Code reads like Xcode's default themes: regular-weight monospace in the
/// label colour, keywords in semibold (not bold), and a muted set of hues
/// that stays legible without shouting in light and dark.
abstract final class CodeSyntaxTheme {
  /// Monospace family on Apple platforms: the system monospaced font
  /// (SF Mono), as `UIFont.monospacedSystemFont` returns it. The public-looking
  /// names ("SF Mono", "SFMono-Regular") do not resolve in Flutter on iOS and
  /// silently fall back to proportional SF Pro; this one does. Menlo covers
  /// systems where it is unavailable.
  static const String appleFamily = '.AppleSystemUIFontMonospaced';

  /// Fallbacks tried in order when [appleFamily] is unavailable.
  static const List<String> appleFallbackFamilies = <String>['Menlo'];

  /// Monospace family elsewhere.
  static const String defaultFamily = 'monospace';

  /// Code block text size and line height (13/19).
  static const double fontSize = 13;
  static const double lineHeight = 19;

  /// Whether [platform] uses the Apple monospace family.
  static bool usesAppleFamily(TargetPlatform platform) =>
      platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;

  /// Applies the platform's monospace family to [style].
  static TextStyle monospace(TextStyle style, TargetPlatform platform) {
    if (!usesAppleFamily(platform)) {
      return style.copyWith(fontFamily: defaultFamily);
    }
    return style.copyWith(
      fontFamily: appleFamily,
      fontFamilyFallback: appleFallbackFamilies,
    );
  }

  /// The card a code block is drawn on: a neutral tint of the label colour, so
  /// that it sits in the monochrome page.
  static Color cardTint(ConduitThemeExtension theme) =>
      theme.textPrimary.withValues(alpha: theme.isDark ? 0.09 : 0.04);

  /// highlight.js class name → style. Colours only; the root text colour and
  /// typeface come from the code style. One set of hues serves every palette of
  /// the same brightness, each moved as far as 4.5:1 on that palette's card
  /// takes: blocks stand on the page, in a sheet or a thread, too.
  ///
  /// The same map comes back for the same colours, so it can key a cache.
  static Map<String, TextStyle> highlightTheme(
    ConduitThemeExtension theme, {
    required bool boldText,
  }) {
    final card = Color.alphaBlend(cardTint(theme), theme.surfaceBackground);
    final key = (theme.isDark, boldText, card.toARGB32());
    final known = _themes[key];
    if (known != null) return known;
    // The palettes in use at once are few; a device's own can change.
    if (_themes.length >= 16) _themes.clear();
    final styles = _build((theme.isDark ? _dark : _light).on(card));
    return _themes[key] = boldText ? _withBoldText(styles) : styles;
  }

  static final _themes = <(bool, bool, int), Map<String, TextStyle>>{};

  static const FontWeight _keywordWeight = FontWeight.w600;

  static const _light = _SyntaxPalette(
    keyword: Color(0xFF9B2393),
    string: Color(0xFFC41A16),
    number: Color(0xFF1C00CF),
    comment: Color(0xFF66737F),
    declaration: Color(0xFF0F68A0),
    type: Color(0xFF0B4F79),
    builtIn: Color(0xFF6C36A9),
    attribute: Color(0xFF815F03),
    meta: Color(0xFF643820),
    variable: Color(0xFF326D74),
    addition: Color(0xFF1A7F37),
    deletion: Color(0xFFB42318),
  );

  static const _dark = _SyntaxPalette(
    keyword: Color(0xFFFF7AB2),
    string: Color(0xFFFF8170),
    number: Color(0xFFD9C97C),
    comment: Color(0xFF8A96A2),
    declaration: Color(0xFF4EB0CC),
    type: Color(0xFFD0A8FF),
    builtIn: Color(0xFFB281EB),
    attribute: Color(0xFFCC9768),
    meta: Color(0xFFFD8F3F),
    variable: Color(0xFF67B7A4),
    addition: Color(0xFF6CC77A),
    deletion: Color(0xFFFF8170),
  );

  /// Only the styles that name a weight: the others take the code's own.
  static Map<String, TextStyle> _withBoldText(Map<String, TextStyle> theme) =>
      theme.map(
        (key, style) => MapEntry(
          key,
          style.fontWeight == null ? style : style.withBoldText(true),
        ),
      );

  static Map<String, TextStyle> _build(_SyntaxPalette p) {
    TextStyle color(Color value) => TextStyle(color: value);
    final keyword = TextStyle(color: p.keyword, fontWeight: _keywordWeight);
    final styles = <CodeTokenRole, TextStyle>{
      CodeTokenRole.keyword: keyword,
      CodeTokenRole.docTag: TextStyle(
        color: p.comment,
        fontWeight: _keywordWeight,
      ),
      CodeTokenRole.comment: color(p.comment),
      CodeTokenRole.string: color(p.string),
      CodeTokenRole.number: color(p.number),
      CodeTokenRole.declaration: color(p.declaration),
      CodeTokenRole.strong: const TextStyle(fontWeight: _keywordWeight),
      CodeTokenRole.type: color(p.type),
      CodeTokenRole.builtIn: color(p.builtIn),
      CodeTokenRole.name: color(p.keyword),
      CodeTokenRole.attribute: color(p.attribute),
      CodeTokenRole.meta: color(p.meta),
      CodeTokenRole.variable: color(p.variable),
      CodeTokenRole.addition: color(p.addition),
      CodeTokenRole.deletion: color(p.deletion),
      CodeTokenRole.emphasis: const TextStyle(fontStyle: FontStyle.italic),
    };
    return codeTokenRoles.map((key, role) => MapEntry(key, styles[role]!));
  }
}

@immutable
class _SyntaxPalette {
  const _SyntaxPalette({
    required this.keyword,
    required this.string,
    required this.number,
    required this.comment,
    required this.declaration,
    required this.type,
    required this.builtIn,
    required this.attribute,
    required this.meta,
    required this.variable,
    required this.addition,
    required this.deletion,
  });

  /// These, as they read on [card].
  _SyntaxPalette on(Color card) {
    Color read(Color color) => withMinContrast(color, card, 4.5);
    return _SyntaxPalette(
      keyword: read(keyword),
      string: read(string),
      number: read(number),
      comment: read(comment),
      declaration: read(declaration),
      type: read(type),
      builtIn: read(builtIn),
      attribute: read(attribute),
      meta: read(meta),
      variable: read(variable),
      addition: read(addition),
      deletion: read(deletion),
    );
  }

  final Color keyword;
  final Color string;
  final Color number;
  final Color comment;
  final Color declaration;
  final Color type;
  final Color builtIn;
  final Color attribute;
  final Color meta;
  final Color variable;
  final Color addition;
  final Color deletion;
}
