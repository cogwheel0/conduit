part of 'web_content_embed.dart';

class _EmbedLoadingCard extends StatelessWidget {
  const _EmbedLoadingCard({this.height = _embedFallbackHeight});

  final double height;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: SizedBox(
        height: height,
        child: const Center(child: AdaptiveProgressIndicator()),
      ),
    );
  }
}

/// Why embedded content did not load: what the web view said, the status
/// the server answered with, or neither.
class _EmbedLoadFailure {
  const _EmbedLoadFailure({this.description, this.statusCode});

  /// The web view's own words for a failed load, in the system's language.
  final String? description;
  final int? statusCode;

  String message(AppLocalizations? l10n) {
    if (description case final said? when said.isNotEmpty) return said;
    if (statusCode case final status?) {
      return l10n?.embedLoadFailedWithStatus(status) ??
          'Unable to load embedded content (HTTP $status).';
    }
    return l10n?.embedLoadFailed ?? 'Unable to load embedded content.';
  }
}

class _EmbedFallbackCard extends StatelessWidget {
  const _EmbedFallbackCard({required this.source, required this.message});

  final String source;
  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              message,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
            if (webEmbedRemoteAddress(source) case final address?) ...[
              const SizedBox(height: Spacing.xs),
              SelectableText(
                address,
                magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                style: AppTypography.codeStyle.copyWith(color: theme.codeText),
                contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EmbedDeferredCard extends StatelessWidget {
  const _EmbedDeferredCard({
    required this.title,
    required this.description,
    required this.onOpen,
  });

  final String title;
  final String description;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: theme.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              description,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
            const SizedBox(height: Spacing.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: _OpenPreviewButton(onPressed: onOpen),
            ),
          ],
        ),
      ),
    );
  }
}

class _OpenPreviewButton extends StatelessWidget {
  const _OpenPreviewButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => AdaptiveButton(
    onPressed: onPressed,
    label: AppLocalizations.of(context)?.openPreview ?? 'Open preview',
    labelStyle: AppTypography.bodyMediumStyle,
    style: AdaptiveButtonStyle.plain,
    size: AdaptiveButtonSize.large,
    // Many of them scroll by in a chat.
    useNative: false,
  );
}
