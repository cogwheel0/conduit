part of 'web_content_embed.dart';

class _EmbedLoadingCard extends StatelessWidget {
  const _EmbedLoadingCard();

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: const SizedBox(
        height: _embedFallbackHeight,
        child: Center(child: AdaptiveProgressIndicator()),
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
