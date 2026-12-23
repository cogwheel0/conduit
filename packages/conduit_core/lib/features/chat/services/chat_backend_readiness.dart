/// Whether a chat's backend can take a turn now, asked before a send,
/// regenerate or edit writes anything.
library;

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSendNotSent;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// Why a chat's backend cannot take a turn now.
enum ChatBackendNotReady {
  /// No Open WebUI server, or one that is signed out.
  openWebUiSignedOut,

  /// No LibreChat account signed in.
  libreChatSignedOut,

  /// Hermes is not set up.
  hermesNotConfigured,

  /// Hermes is turned off, with a connection saved.
  hermesTurnedOff,

  /// A Hermes gateway that signs in natively and has not signed in yet.
  hermesAwaitsSignIn,

  /// A Direct or Apple model whose connection was removed, turned off or is
  /// no longer offered: the core would refuse it only after an edit has cut
  /// the transcript.
  modelUnavailable,
}

/// A turn refused by [requireChatBackendReady] before anything was written.
final class ChatBackendNotReadyException implements Exception {
  const ChatBackendNotReadyException(this.reason);

  final ChatBackendNotReady reason;

  @override
  String toString() => 'ChatBackendNotReadyException: ${reason.name}';
}

/// Why [model]'s backend cannot take a turn now, or null when it can.
///
/// The open [conversation] also names the backend: a Hermes or LibreChat
/// chat answers through its own backend whichever model is selected. With
/// [openChatDecides] (a regenerate), an open chat alone names it, as the
/// regenerate routes: its binding wins over the composer's model.
///
/// Offline is not "not ready": a signed-in Open WebUI account stays
/// signed in without a connection, and its sends queue.
ChatBackendNotReady? chatBackendNotReady(
  dynamic ref,
  Model model, {
  Conversation? conversation,
  bool openChatDecides = false,
}) {
  final byChat = openChatDecides && conversation != null;
  if (_answersOnHermes(model, conversation, byChat: byChat)) {
    final config = ref.read(hermesConfigProvider) as HermesConfig;
    if (ref.read(hermesApiServiceProvider) == null) {
      return !config.enabled &&
              HermesConfig.connectionOrigin(config.baseUrl) != null
          ? ChatBackendNotReady.hermesTurnedOff
          : ChatBackendNotReady.hermesNotConfigured;
    }
    if (config.awaitsSignIn) {
      return ChatBackendNotReady.hermesAwaitsSignIn;
    }
    return null;
  }
  if (isLibreChatConversation(conversation) ||
      (!byChat && isLibreChatModel(model))) {
    return ref.read(libreChatSessionHandleProvider) == null
        ? ChatBackendNotReady.libreChatSignedOut
        : null;
  }
  final binding = (ref.read(directModelRegistryProvider) as DirectModelRegistry)
      .resolve(model);
  if (binding?.source == DirectModelSource.device) return null;
  // Minted for a connection this device holds, but no longer bound to one:
  // not an Open WebUI model, and nothing can answer it.
  if (binding == null && hasReservedDirectIdentity(model)) {
    return ChatBackendNotReady.modelUnavailable;
  }
  if (ref.read(reviewerModeProvider) == true) return null;
  return openWebUiSignedIn(ref) ? null : ChatBackendNotReady.openWebUiSignedOut;
}

/// Whether a turn answers on Hermes: always in a native Hermes chat, and on a
/// Hermes model unless the open chat alone decides ([byChat]).
bool _answersOnHermes(
  Model model,
  Conversation? conversation, {
  required bool byChat,
}) =>
    isNativeHermesConversation(conversation) ||
    (!byChat && isHermesModel(model));

/// Whether an Open WebUI account is signed in, with its client built.
///
/// Both: a configured server whose session ended still has a client, and a
/// signed-in account has none while its server list is read again (an
/// account added, switched to, or its servers saved).
bool openWebUiSignedIn(dynamic ref) =>
    ref.read(apiServiceProvider) != null &&
    ref.read(isAuthenticatedProvider2) == true;

/// Throws [ChatBackendNotReadyException] when [model]'s backend cannot take
/// a turn now ([chatBackendNotReady]). No model is left to the caller.
///
/// A Hermes turn first waits for the saved Hermes secrets: on a cold start
/// the config is built before they are read, and looks unconfigured until
/// then. One kept in the account's store waits for that ([accountStoreForTurn]).
/// Only then is a future returned; every other backend is answered
/// synchronously (the throw included), so a caller that awaits only a
/// non-null result writes its optimistic rows in the same turn of the loop.
Future<void>? requireChatBackendReady(
  dynamic ref,
  Model? model, {
  Conversation? conversation,
  bool openChatDecides = false,
}) {
  if (model == null) return null;
  void check() {
    final reason = chatBackendNotReady(
      ref,
      model,
      conversation: conversation,
      openChatDecides: openChatDecides,
    );
    if (reason != null) throw ChatBackendNotReadyException(reason);
  }

  if (_answersOnHermes(
    model,
    conversation,
    byChat: openChatDecides && conversation != null,
  )) {
    final config =
        ref.read(hermesConfigProvider.notifier) as HermesConfigController;
    return Future<void>.sync(() async {
      await config.waitForSecretsHydration();
      check();
    });
  }
  check();
  return accountStoreForTurn(
    ref,
    model,
    conversation: conversation,
    composer: !openChatDecides,
  );
}

/// Whether the chat of a turn on [model] in [conversation], a new chat when
/// null, is kept in the Open WebUI account's own store. A new Direct chat is
/// when it syncs with Open WebUI.
bool turnUsesAccountStore(
  dynamic ref,
  Model model, {
  Conversation? conversation,
}) {
  if (ref.read(reviewerModeProvider) == true) return false;
  if (conversation != null) {
    return !isTemporaryChat(conversation.id) &&
        (chatStorageKindOf(conversation) ?? ChatStorageKind.openWebUi) ==
            ChatStorageKind.openWebUi;
  }
  if (isHermesModel(model) ||
      isLibreChatModel(model) ||
      ref.read(temporaryChatEnabledProvider) == true) {
    return false;
  }
  final binding = (ref.read(directModelRegistryProvider) as DirectModelRegistry)
      .resolve(model);
  return binding?.source != DirectModelSource.device ||
      (ref.read(directHistoryPolicyProvider) ==
              DirectHistoryPolicy.syncWithOpenWebUI &&
          openWebUiSignedIn(ref));
}

/// The store of the account a sign-in just made current, once it is open: a
/// sign-in first clears what another account may have left there, and a turn
/// taken before that has nowhere to be kept. Null when the turn needs no store
/// ([turnUsesAccountStore]) or has it, so that it goes on at once.
///
/// Afterwards the turn is still what was asked for: the same account at the
/// same address, for one in the app's [openChat] that chat and its folder too,
/// and for the app's [composer] the model it shows as well. Throws
/// [ChatSendNotSent] otherwise, and [ChatBackendNotReadyException] when the
/// store never opened, which only a new sign-in tries again; a new Direct chat
/// is kept on this device then.
Future<void>? accountStoreForTurn(
  dynamic ref,
  Model model, {
  Conversation? conversation,
  bool openChat = false,
  bool composer = false,
}) {
  if (_accountStore(ref) != null ||
      !(ref.exists(openWebUiAccountStorageIsolationProvider) as bool) ||
      !turnUsesAccountStore(ref, model, conversation: conversation)) {
    return null;
  }
  List<Object?> asked() => [
    ref.read(apiServiceProvider),
    ref.read(openWebUiAuthSessionEpochProvider),
    if (openChat || composer) ...[
      (ref.read(activeConversationProvider) as Conversation?)?.id,
      ref.read(pendingFolderIdProvider),
    ],
    if (composer) (ref.read(selectedModelProvider) as Model?)?.id,
  ];
  final before = asked();
  final isolation = ref.read(
    openWebUiAccountStorageIsolationProvider.notifier,
  ) as OpenWebUiAccountStorageIsolation;
  return () async {
    // One that begins while another is waited for is waited for too.
    Future<void>? settled;
    while (!identical(settled, isolation.settled)) {
      await (settled = isolation.settled);
    }
    if (!const ListEquality<Object?>().equals(asked(), before)) {
      throw ChatSendNotSent('What was asked for changed before it was sent.');
    }
    if (_accountStore(ref) == null) requireAccountStore(ref, model);
  }();
}

/// Refuses a turn on [model] that belongs in the account's store while that is
/// closed. A new Direct chat is not: this device keeps it.
void requireAccountStore(dynamic ref, Model model) {
  if (_accountStore(ref) != null ||
      !(ref.exists(openWebUiAccountStorageIsolationProvider) as bool) ||
      (ref.read(directModelRegistryProvider) as DirectModelRegistry)
              .resolve(model)
              ?.source ==
          DirectModelSource.device) {
    return;
  }
  throw const ChatBackendNotReadyException(
    ChatBackendNotReady.openWebUiSignedOut,
  );
}

AppDatabase? _accountStore(dynamic ref) {
  try {
    return ref.read(appDatabaseProvider) as AppDatabase?;
  } catch (_) {
    return null;
  }
}
