import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../chat/providers/composer_draft_provider.dart';
import '../../chat/widgets/modern_chat_input.dart';

/// The open channel's composer, or the "Read-only" notice in its place on a
/// direct message whose other members are all archived
/// ([dmWithOnlyArchivedMembers]).
class ChannelComposer extends ConsumerWidget {
  const ChannelComposer({
    super.key,
    required this.channelId,
    required this.onSendMessage,
    required this.placeholder,
    required this.overflowButtonBuilder,
  });

  final String channelId;
  final void Function(String) onSendMessage;
  final String placeholder;
  final Widget Function(double size) overflowButtonBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final channel = ref.watch(activeChannelProvider);
    final user = ref.watch(currentUserProvider2);
    if (channel != null &&
        channel.id == channelId &&
        dmWithOnlyArchivedMembers(channel, userId: user?.id)) {
      return const _ReadOnlyNotice();
    }
    return RepaintBoundary(
      child: ProviderScope(
        overrides: [
          composerDraftContextProvider.overrideWithValue(
            ephemeralComposerDraftContext(
              scope: 'channel',
              chatId: channelId,
              session: (
                ref.watch(apiServiceProvider),
                ref.watch(openWebUiAuthSessionEpochProvider),
              ),
            ),
          ),
        ],
        child: ModernChatInput(
          onSendMessage: onSendMessage,
          placeholder: placeholder,
          overflowButtonBuilder: overflowButtonBuilder,
          bottomPadding: 0,
        ),
      ),
    );
  }
}

class _ReadOnlyNotice extends StatelessWidget {
  const _ReadOnlyNotice();

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Container(
      key: const ValueKey<String>('channel-read-only-notice'),
      margin: const EdgeInsets.symmetric(horizontal: Spacing.md),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Row(
        children: [
          Icon(
            context.usesCupertinoChrome
                ? CupertinoIcons.eye
                : Icons.visibility_outlined,
            size: IconSize.sm,
            color: theme.iconSecondary,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Text(
              AppLocalizations.of(context)!.readOnly,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
