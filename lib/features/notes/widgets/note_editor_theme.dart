import 'package:fleather/fleather.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/theme/bold_text.dart';
import '../../../shared/theme/theme_extensions.dart';

/// Builds the rich-note editor theme from Conduit's semantic color tokens.
///
/// Fleather's fallback block styles derive their colors from a separate
/// [DefaultTextStyle]. Every block type must therefore be mapped explicitly so
/// headings and lists remain readable in both brightness modes.
FleatherThemeData buildNoteEditorFleatherTheme(BuildContext context) {
  final theme = context.conduitTheme;
  final fallback = FleatherThemeData.fallback(context);
  // The editor draws its lines as raw rich text, which Bold Text never
  // reaches. Fleather's headings are lighter than its body, so under Bold
  // Text they take a heavier weight than the body rather than a mapped one,
  // and bold words in them the heaviest.
  final boldText = MediaQuery.boldTextOf(context);
  TextStyle heading(TextStyle style) =>
      boldText ? style.copyWith(fontWeight: FontWeight.w800) : style;
  final base = AppTypography.bodyLargeStyle
      .copyWith(color: theme.textPrimary, height: 1.8)
      .withBoldText(boldText);

  TextStyle blockStyle(TextStyle source, {Color? color}) {
    return base
        .merge(source)
        .copyWith(
          color: color ?? theme.textPrimary,
          fontFamily: AppTypography.fontFamily,
          fontWeight: boldText ? base.fontWeight : null,
        );
  }

  TextBlockTheme themedBlock(
    TextBlockTheme source, {
    TextStyle? style,
    BoxDecoration? decoration,
  }) {
    return TextBlockTheme(
      style: style ?? blockStyle(source.style),
      spacing: source.spacing,
      lineSpacing: source.lineSpacing,
      decoration: decoration ?? source.decoration,
    );
  }

  TextStyle inlineCodeStyle(TextStyle? source) {
    return (source ?? fallback.inlineCode.style).copyWith(
      color: theme.codeText,
      fontFamily: AppTypography.monospaceFontFamily,
    );
  }

  // Fleather lays a code style over bold, and its own ones for headings name
  // light weights: under Bold Text code takes the weight around it.
  TextStyle headingCodeStyle(TextStyle? source) => inlineCodeStyle(
    boldText
        ? fallback.inlineCode.style.copyWith(fontSize: source?.fontSize)
        : source,
  );

  return fallback.copyWith(
    paragraph: TextBlockTheme(
      style: base,
      spacing: const VerticalSpacing(top: 0, bottom: 6),
    ),
    // Fleather builds this one on the style around the page, where Flutter's
    // own for text without a style applies.
    heading1: themedBlock(
      fallback.heading1,
      style: heading(
        blockStyle(
          TextStyle(
            fontSize: fallback.heading1.style.fontSize,
            height: fallback.heading1.style.height,
            fontWeight: fallback.heading1.style.fontWeight,
          ),
        ),
      ),
    ),
    heading2: themedBlock(
      fallback.heading2,
      style: heading(blockStyle(fallback.heading2.style)),
    ),
    heading3: themedBlock(
      fallback.heading3,
      style: heading(blockStyle(fallback.heading3.style)),
    ),
    heading4: themedBlock(
      fallback.heading4,
      style: heading(blockStyle(fallback.heading4.style)),
    ),
    heading5: themedBlock(
      fallback.heading5,
      style: heading(blockStyle(fallback.heading5.style)),
    ),
    heading6: themedBlock(
      fallback.heading6,
      style: heading(blockStyle(fallback.heading6.style)),
    ),
    lists: themedBlock(fallback.lists, style: base),
    quote: themedBlock(
      fallback.quote,
      style: blockStyle(fallback.quote.style, color: theme.textSecondary),
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(width: 4, color: theme.dividerColor),
        ),
      ),
    ),
    code: themedBlock(
      fallback.code,
      style: fallback.code.style
          .copyWith(
            color: theme.codeText,
            fontFamily: AppTypography.monospaceFontFamily,
          )
          .withBoldText(boldText),
      decoration: BoxDecoration(
        color: theme.codeBackground,
        border: Border.all(color: theme.codeBorder),
        borderRadius:
            fallback.code.decoration?.borderRadius ?? BorderRadius.circular(2),
      ),
    ),
    inlineCode: InlineCodeThemeData(
      style: inlineCodeStyle(fallback.inlineCode.style),
      heading1: headingCodeStyle(fallback.inlineCode.heading1),
      heading2: headingCodeStyle(fallback.inlineCode.heading2),
      heading3: headingCodeStyle(fallback.inlineCode.heading3),
      backgroundColor: theme.codeBackground,
      radius: fallback.inlineCode.radius,
    ),
    horizontalRuleThemeData: HorizontalRuleThemeData(
      height: fallback.horizontalRule.height,
      thickness: fallback.horizontalRule.thickness,
      color: theme.dividerColor,
    ),
    bold: const TextStyle(fontWeight: FontWeight.bold).withBoldText(boldText),
    italic: const TextStyle(fontStyle: FontStyle.italic),
    link: TextStyle(
      color: theme.accentText,
      decoration: TextDecoration.underline,
    ),
  );
}
