import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/app_localizations.dart';
import '../theme/theme_extensions.dart';
import '../utils/conversation_context_menu.dart';
import 'conduit_components.dart';
import 'platform_ui/vocabulary.dart';

/// A message sent from here, as [child] draws it: fainter on its way, and with
/// Retry under it once it wasn't sent.
class UnsentMessage extends StatelessWidget {
  const UnsentMessage({
    super.key,
    required this.failed,
    required this.onRetry,
    required this.child,
    this.sending = true,
    this.reason,
    this.own = false,
  });

  final bool failed;

  /// Whether it is still on its way.
  final bool sending;

  /// Why it wasn't sent, in the server's words.
  final String? reason;

  /// It stands on the right, as one's own messages do there.
  final bool own;
  final VoidCallback onRetry;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    return Column(
      crossAxisAlignment: own
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        Opacity(opacity: failed || !sending ? 1 : 0.6, child: child),
        if (failed)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  [l10n.nativeChatPageNotSent, ?reason].join(' · '),
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.error,
                  ),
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
List<ConduitContextMenuAction> unsentMessageActions(
  AppLocalizations l10n, {
  required bool failed,
  required String text,
  required VoidCallback onRetry,
  required VoidCallback onDrop,
}) => [
  if (failed)
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.arrow_clockwise,
      sfSymbol: 'arrow.clockwise',
      materialIcon: Icons.refresh,
      label: l10n.retry,
      onSelected: () async => onRetry(),
    ),
  if (text.isNotEmpty)
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.doc_on_doc,
      sfSymbol: 'doc.on.doc',
      materialIcon: Icons.copy_outlined,
      label: l10n.copy,
      onSelected: () =>
          Clipboard.setData(ClipboardData(text: text)),
    ),
  if (failed)
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.delete,
      sfSymbol: 'trash',
      materialIcon: Icons.delete_outline,
      label: l10n.channelMessageDelete,
      destructive: true,
      onSelected: () async => onDrop(),
    ),
];
