import 'package:material_ui/material_ui.dart';

import '../theme/theme_extensions.dart';

class ComposerPromptSurface extends StatelessWidget {
  const ComposerPromptSurface({
    super.key,
    this.semanticsLabel,
    required this.child,
    this.surfaceKey,
  });

  /// What a screen reader calls the whole card. Null for one whose title is a
  /// [ComposerPromptHeading]: each of its parts is then read by itself.
  final String? semanticsLabel;
  final Widget child;
  final Key? surfaceKey;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Semantics(
      container: true,
      explicitChildNodes: semanticsLabel == null,
      liveRegion: semanticsLabel != null,
      label: semanticsLabel,
      child: Material(
        color: Colors.transparent,
        child: Container(
          key: surfaceKey,
          padding: const EdgeInsets.all(Spacing.md),
          decoration: BoxDecoration(
            color: theme.surfaceBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.card),
            border: Border.all(color: theme.cardBorder),
            boxShadow: ConduitShadows.card(context),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// What a prompt card asks: said as the card appears, after its title.
class ComposerPromptQuestion extends StatelessWidget {
  const ComposerPromptQuestion({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Semantics(container: true, liveRegion: true, child: child);
}

/// A prompt card's title: a heading, said as the card appears.
class ComposerPromptHeading extends StatelessWidget {
  const ComposerPromptHeading(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    liveRegion: true,
    child: Text(
      text,
      style: AppTypography.standard.copyWith(
        fontWeight: FontWeight.w600,
        color: context.conduitTheme.textPrimary,
      ),
    ),
  );
}
