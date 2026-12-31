import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';

/// Who is writing in the open channel. It lies over the messages, on the page's own
/// colour, and takes no room of theirs.
class ChannelTypingLine extends ConsumerWidget {
  const ChannelTypingLine({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final typing = ref.watch(channelTypingUsersProvider).values.toList();
    if (typing.isEmpty) return const SizedBox.shrink();
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return IgnorePointer(
      child: Align(
        alignment: AlignmentDirectional.bottomStart,
        heightFactor: 1,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.surfaceBackground,
            borderRadius: const BorderRadius.all(Radius.circular(Spacing.sm)),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xxs,
            ),
            child: Text(
              switch (typing) {
                [final one] => l10n.channelTypingOne(one),
                [final a, final b] => l10n.channelTypingTwo(a, b),
                _ => l10n.channelTypingMany,
              },
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
                fontStyle: FontStyle.italic,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
