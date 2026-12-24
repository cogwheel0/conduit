import 'package:conduit_core/features/chat/views/code_block.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../../theme/bold_text.dart';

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

  /// highlight.js class name → style. Colours only; the root text colour and
  /// typeface come from the code style, so the map is shared by every
  /// palette of the same brightness.
  ///
  /// The same map comes back for the same arguments, so it can key a cache.
  static Map<String, TextStyle> highlightTheme({
    required bool isDark,
    required bool boldText,
  }) => switch ((isDark, boldText)) {
    (false, false) => _light,
    (true, false) => _dark,
    (false, true) => _lightBoldText,
    (true, true) => _darkBoldText,
  };

  static const FontWeight _keywordWeight = FontWeight.w600;

  static final Map<String, TextStyle> _light = _build(
    const _SyntaxPalette(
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
    ),
  );

  static final Map<String, TextStyle> _dark = _build(
    const _SyntaxPalette(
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
    ),
  );

  static final Map<String, TextStyle> _lightBoldText = _withBoldText(_light);
  static final Map<String, TextStyle> _darkBoldText = _withBoldText(_dark);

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
