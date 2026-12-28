import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';

import '../services/native_sheet_bridge.dart';

/// Forgets the saved LibreChat account that cannot be read it names.
const nativeLibreChatRemoveUnreadActionId = 'account-librechat-remove-unread';

/// What Accounts shows for a saved LibreChat account that cannot be read:
/// that it cannot, its server's host when known, and the way to remove it,
/// asked first.
NativeSheetSectionConfig unreadLibreChatAccountSection(
  AppLocalizations l10n,
  LibreChatUnreadAccount entry,
) => NativeSheetSectionConfig(
  items: [
    NativeSheetItemConfig(
      id: entry.id,
      title: l10n.libreChatAccountUnread,
      subtitle: [l10n.libreChatTitle, ?entry.host].join(' · '),
      sfSymbol: 'exclamationmark.triangle',
      kind: NativeSheetItemKind.info,
    ),
    NativeSheetItemConfig(
      id: '$nativeLibreChatRemoveUnreadActionId:${entry.id}',
      title: l10n.browserSignInRemove,
      sfSymbol: 'trash',
      destructive: true,
      showsDisclosure: false,
      confirmMessage: l10n.accountsSignOutConfirmMessage,
      actionId: nativeLibreChatRemoveUnreadActionId,
      actionValue: entry.id,
    ),
  ],
);
