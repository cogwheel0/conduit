import 'package:conduit_core/database/database_manager.dart' show KeptOnlyHere;
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show waitingMessagesProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit/l10n/app_localizations.dart';

import '../../core/services/haptic_service.dart';
import '../theme/theme_extensions.dart';
import 'conduit_components.dart';
import 'themed_dialogs.dart';

/// That a sign-out deletes for good what is [onlyHere]; null where nothing is.
String? signOutDeletesMessage(AppLocalizations l10n, KeptOnlyHere onlyHere) =>
    switch (onlyHere) {
      (chats: true, notes: true) => l10n.signOutDeletesChatsAndNotesHere,
      (chats: true, notes: false) => l10n.signOutDeletesChatsHere,
      (chats: false, notes: true) => l10n.signOutDeletesNotesHere,
      (chats: false, notes: false) => null,
    };

/// What signing out of every account takes along: first what is [onlyHere];
/// [messagesWait] adds the messages that wait in their chats.
String signOutOptionsMessage(
  AppLocalizations l10n, {
  required KeptOnlyHere onlyHere,
  required bool messagesWait,
}) => [
  ?signOutDeletesMessage(l10n, onlyHere),
  l10n.signOutOptionsDescription,
  if (messagesWait) l10n.accountsSignOutLosesQueued,
].join('\n\n');

/// Shows the sign-out confirmation and returns whether server connection
/// details should remain on this device. A null result means the user
/// cancelled.
Future<bool?> showSignOutOptionsDialog(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final onlyHere = await container.read(keptOnlyHereProvider.notifier).read();
  if (!context.mounted) return null;
  final waiting = container.read(waitingMessagesProvider)();
  return ThemedDialogs.showCustom<bool>(
    context: context,
    builder: (_) => _SignOutOptionsDialog(
      onlyHere: onlyHere,
      messagesWait: waiting.kept || waiting.lost,
    ),
  );
}

class _SignOutOptionsDialog extends StatefulWidget {
  const _SignOutOptionsDialog({
    required this.onlyHere,
    required this.messagesWait,
  });

  final KeptOnlyHere onlyHere;
  final bool messagesWait;

  @override
  State<_SignOutOptionsDialog> createState() => _SignOutOptionsDialogState();
}

class _SignOutOptionsDialogState extends State<_SignOutOptionsDialog> {
  bool _keepServerDetails = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;

    return ThemedDialogs.buildBase(
      context: context,
      title: l10n.signOut,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            signOutOptionsMessage(
              l10n,
              onlyHere: widget.onlyHere,
              messagesWait: widget.messagesWait,
            ),
            style: AppTypography.bodyMediumStyle.copyWith(
              color: theme.textSecondary,
            ),
          ),
          const SizedBox(height: Spacing.sm),
          CheckboxListTile.adaptive(
            key: const Key('sign-out-keep-server-details'),
            value: _keepServerDetails,
            onChanged: (value) {
              ConduitHaptics.selectionClick();
              setState(() => _keepServerDetails = value ?? false);
            },
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(
              l10n.keepServerDetails,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: theme.textPrimary,
              ),
            ),
            subtitle: Text(
              l10n.keepServerDetailsDescription,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ),
        ],
      ),
      actions: [
        ConduitTextButton(
          text: l10n.cancel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        ConduitTextButton(
          key: const Key('sign-out-confirm'),
          text: l10n.signOut,
          onPressed: () => Navigator.of(context).pop(_keepServerDetails),
          isDestructive: true,
        ),
      ],
      scrollable: true,
    );
  }
}
