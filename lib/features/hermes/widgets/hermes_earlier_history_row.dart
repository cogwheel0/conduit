import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageByIdProvider;
import 'package:conduit_core/features/hermes/providers/hermes_earlier_history.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// The first row of a Hermes chat that shows only its newest page: [child],
/// under a line saying its earlier messages are being read, or that reading
/// them failed, with a retry.
class HermesEarlierHistoryRow extends ConsumerWidget {
  const HermesEarlierHistoryRow({
    super.key,
    required this.messageId,
    required this.child,
  });

  final String messageId;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pending = ref.watch(
      chatMessageByIdProvider(messageId).select(
        (message) =>
            message?.metadata?[kHermesEarlierHistoryPendingMeta] == true,
      ),
    );
    if (!pending) return child;
    final conversationId = ref.watch(
      activeConversationProvider.select((conversation) => conversation?.id),
    );
    final history = ref.watch(hermesEarlierHistoryProvider);
    final ours = history != null && history.conversationId == conversationId;
    // A page shown with no read under way (a chat restored as it was
    // left) starts one, so the line never says it is loading for nothing.
    if (!ours) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) {
          ref.read(hermesEarlierHistoryProvider.notifier).fill();
        }
      });
    }
    final failed = ours && history.status == HermesEarlierHistoryStatus.failed;
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final style = AppTypography.bodySmallStyle.copyWith(
      color: failed ? theme.error : theme.textSecondary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          key: const ValueKey<String>('hermes-earlier-history'),
          padding: const EdgeInsets.symmetric(vertical: Spacing.md),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (failed) ...[
                Flexible(
                  child: Text(l10n.hermesEarlierMessagesFailed, style: style),
                ),
                const SizedBox(width: Spacing.sm),
                AdaptiveButton(
                  onPressed: () =>
                      ref.read(hermesEarlierHistoryProvider.notifier).fill(),
                  label: l10n.retry,
                  style: AdaptiveButtonStyle.tinted,
                  size: AdaptiveButtonSize.small,
                ),
              ] else ...[
                const SizedBox.square(
                  dimension: IconSize.sm,
                  child: AdaptiveProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: Spacing.sm),
                Flexible(
                  child: Text(l10n.hermesEarlierMessagesLoading, style: style),
                ),
              ],
            ],
          ),
        ),
        child,
      ],
    );
  }
}
