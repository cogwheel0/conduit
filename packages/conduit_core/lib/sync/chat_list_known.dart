import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart'
    show LibreChatSyncEngine;
import 'package:conduit_core/providers/app_providers.dart'
    show conversationsProvider;
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/sync/chat_adapter.dart' show kChatPullWatermarkKey;

/// Whether the whole chat list of the account that has the chats was ever read
/// from its server, by what is kept of that beside the chats. Not so until its
/// database is open.
final accountChatListReadProvider = StreamProvider<bool>((ref) {
  final (database, key) = switch (ref.watch(primaryAccountKindProvider)) {
    PrimaryAccountKind.openWebUi => (
      ref.watch(appDatabaseProvider),
      kChatPullWatermarkKey,
    ),
    PrimaryAccountKind.libreChat => (
      ref.watch(libreChatDatabaseProvider),
      LibreChatSyncEngine.watermarkKey,
    ),
  };
  return database?.syncMetaDao.watchHas(key) ?? Stream.value(false);
});

/// Whether an empty chat list means that there are no chats: the account's own
/// list was read, or nobody is signed in and only this device has chats. Not so
/// while an account is signed in, left, or changed for another.
final emptyChatListIsKnownProvider = Provider<bool>((ref) {
  // The rows of the account before, or none yet.
  if (ref.watch(conversationsProvider.select((list) => list.isLoading))) {
    return false;
  }
  return switch (ref.watch(primaryAuthNavigationStateProvider)) {
    AuthNavigationState.loading => false,
    AuthNavigationState.authenticated => switch (ref.watch(
      accountChatListReadProvider,
    )) {
      AsyncData(:final value, isLoading: false) => value,
      _ => false,
    },
    AuthNavigationState.needsLogin || AuthNavigationState.error =>
      ref.watch(openWebUiDatabaseAccessProvider) !=
          OpenWebUiDatabaseAccessPhase.purging,
  };
});
