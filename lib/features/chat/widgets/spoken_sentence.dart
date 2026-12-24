import 'package:flutter/widgets.dart';

import '../../../shared/theme/bold_text.dart';
import '../../../shared/theme/theme_extensions.dart';

/// The sentence being read aloud, with the word being spoken marked.
class SpokenSentence extends StatelessWidget {
  const SpokenSentence(
    this.sentence, {
    super.key,
    required this.wordStart,
    required this.wordEnd,
    required this.style,
  });

  final String sentence;
  final int? wordStart;
  final int? wordEnd;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final boldText = MediaQuery.boldTextOf(context);
    final plain = style
        .copyWith(color: theme.textPrimary)
        .withBoldText(boldText);
    return RichText(
      text: _spans(
        plain,
        plain.copyWith(
          backgroundColor: theme.buttonPrimary.withValues(alpha: 0.25),
          fontWeight: boldTextWeight(FontWeight.w600, boldText: boldText),
        ),
      ),
      textScaler: MediaQuery.textScalerOf(context),
    );
  }

  TextSpan _spans(TextStyle plain, TextStyle marked) {
    final start = wordStart;
    final end = wordEnd;
    if (start == null ||
        end == null ||
        start < 0 ||
        end <= start ||
        start >= sentence.length) {
      return TextSpan(text: sentence, style: plain);
    }
    final safeEnd = end.clamp(0, sentence.length);
    final before = sentence.substring(0, start);
    final after = sentence.substring(safeEnd);
    return TextSpan(
      children: [
        if (before.isNotEmpty) TextSpan(text: before, style: plain),
        TextSpan(text: sentence.substring(start, safeEnd), style: marked),
        if (after.isNotEmpty) TextSpan(text: after, style: plain),
      ],
    );
  }
}
