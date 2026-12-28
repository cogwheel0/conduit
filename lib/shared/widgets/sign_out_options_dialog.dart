import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show waitingMessagesProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit/l10n/app_localizations.dart';

import '../../core/services/haptic_service.dart';
import '../theme/theme_extensions.dart';
import 'conduit_components.dart';
import 'themed_dialogs.dart';

/// What signing out of every account takes along; [messagesWait] adds the
/// messages that wait in their chats.
String signOutOptionsMessage(
  AppLocalizations l10n, {
  required bool messagesWait,
}) => [
  l10n.signOutOptionsDescription,
  if (messagesWait) l10n.accountsSignOutLosesQueued,
].join('\n\n');

/// Shows the sign-out confirmation and returns whether server connection
/// details should remain on this device. A null result means the user
/// cancelled.
Future<bool?> showSignOutOptionsDialog(BuildContext context) {
  final waiting = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(waitingMessagesProvider)();
  return ThemedDialogs.showCustom<bool>(
    context: context,
    builder: (_) =>
        _SignOutOptionsDialog(messagesWait: waiting.kept || waiting.lost),
  );
}

class _SignOutOptionsDialog extends StatefulWidget {
  const _SignOutOptionsDialog({required this.messagesWait});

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
            signOutOptionsMessage(l10n, messagesWait: widget.messagesWait),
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
