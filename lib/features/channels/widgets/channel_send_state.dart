import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../utils/channel_request_owner.dart';

/// Waits for what comes of [sent]. The message itself shows that it wasn't
/// sent; [say] adds why, where that is known and [shown] still holds.
Future<void> followChannelSend(
  WidgetRef ref,
  Future<void> sent, {
  required bool Function() shown,
  required void Function(Object error) say,
}) async {
  final api = ref.read(apiServiceProvider);
  final session = ref.read(openWebUiAuthSessionEpochProvider);
  try {
    await sent;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'send-failed',
      scope: 'channels/send',
      stackTrace: stackTrace,
      data: {'errorType': error.runtimeType.toString()},
    );
    if (shown() &&
        api != null &&
        isChannelRequestOwnerCurrent(
          ref: ref,
          api: api,
          authSessionEpoch: session,
        )) {
      say(error);
    }
  }
}

/// A message sent from here, as [child] draws it: fainter on its way, and with
/// Retry under it once it wasn't sent.
class ChannelSendState extends StatelessWidget {
  const ChannelSendState({
    super.key,
    required this.send,
    required this.onRetry,
    required this.child,
  });

  final ChannelSend send;
  final VoidCallback onRetry;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Opacity(opacity: send.failed ? 1 : 0.6, child: child),
        if (send.failed)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.nativeChatPageNotSent,
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.error,
                ),
              ),
              const SizedBox(width: Spacing.sm),
              ConduitTextButton(text: l10n.retry, onPressed: onRetry),
            ],
          )
        else
          const SizedBox.shrink(),
      ],
    );
  }
}

/// What can be done with a message the server doesn't have.
List<ConduitContextMenuAction> channelSendActions(
  AppLocalizations l10n,
  ChannelSend send, {
  required VoidCallback onRetry,
  required VoidCallback onDrop,
}) => [
  if (send.failed)
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.arrow_clockwise,
      sfSymbol: 'arrow.clockwise',
      materialIcon: Icons.refresh,
      label: l10n.retry,
      onSelected: () async => onRetry(),
    ),
  if (send.message.content.isNotEmpty)
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.doc_on_doc,
      sfSymbol: 'doc.on.doc',
      materialIcon: Icons.copy_outlined,
      label: l10n.copy,
      onSelected: () =>
          Clipboard.setData(ClipboardData(text: send.message.content)),
    ),
  if (send.failed)
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.delete,
      sfSymbol: 'trash',
      materialIcon: Icons.delete_outline,
      label: l10n.channelMessageDelete,
      destructive: true,
      onSelected: () async => onDrop(),
    ),
];
