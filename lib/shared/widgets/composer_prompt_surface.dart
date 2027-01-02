import 'package:material_ui/material_ui.dart';

import '../../l10n/app_localizations.dart';
import '../theme/theme_extensions.dart';
import 'composer_prompt_column.dart';
import 'conduit_components.dart';

/// The card of something asked above the message box. A screen reader is given
/// its parts one by one: a [ComposerPromptHeading] and a
/// [ComposerPromptQuestion], which are said as it appears, then what answers it.
class ComposerPromptSurface extends StatelessWidget {
  const ComposerPromptSurface({
    super.key,
    required this.child,
    this.surfaceKey,
  });

  final Widget child;
  final Key? surfaceKey;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Semantics(
      container: true,
      explicitChildNodes: true,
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

/// Why an answer did not go out, said as it appears. It goes in the card's
/// footer: below the card it would push the title off the screen.
class ComposerPromptError extends StatelessWidget {
  const ComposerPromptError(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Text(
      text,
      style: AppTypography.bodySmallStyle.copyWith(
        color: context.conduitTheme.error,
      ),
    ),
  );
}

/// A prompt card folded to the [answer] given, until its server has taken it. It
/// never says that it has: the card goes then, or the question is back.
class ComposerPromptAnswered extends StatelessWidget {
  const ComposerPromptAnswered({
    super.key,
    required this.title,
    required this.answer,
    this.unsure = false,
    this.failed,
    this.onSendAgain,
  });

  final String title;

  /// What was chosen or typed; null for a password or a secret.
  final String? answer;

  /// Nothing says whether the answer arrived.
  final bool unsure;

  /// Why sending it again failed, where the card says so itself.
  final String? failed;

  /// Sends the same answer once more while [unsure]; null where it could count
  /// twice.
  final VoidCallback? onSendAgain;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final again = unsure ? onSendAgain : null;
    final answer = this.answer?.trim() ?? '';
    final quiet = AppTypography.bodySmallStyle.copyWith(
      color: theme.textSecondary,
    );
    return ComposerPromptSurface(
      surfaceKey: const ValueKey('composer-prompt-answered'),
      child: ComposerPromptColumn(
        header: [
          ComposerPromptHeading(title),
          const SizedBox(height: Spacing.xs),
        ],
        body: [
          if (answer.isNotEmpty) ...[
            Text(
              answer,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: Spacing.xs),
          ],
          Semantics(
            liveRegion: true,
            child: Text(
              !unsure
                  ? l10n.promptAnswerSending
                  : again == null
                  ? l10n.promptAnswerUnsure
                  : '${l10n.promptAnswerUnsure} ${l10n.promptAnswerCountsOnce}',
              style: quiet,
            ),
          ),
        ],
        footer: [
          if (failed case final failed?) ...[
            const SizedBox(height: Spacing.xs),
            ComposerPromptError(failed),
          ],
          if (again != null) ...[
            const SizedBox(height: Spacing.sm),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: ConduitButton(
                text: l10n.promptAnswerSendAgain,
                isCompact: true,
                onPressed: again,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
