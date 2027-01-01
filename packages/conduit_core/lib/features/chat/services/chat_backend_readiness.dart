/// Whether a chat's backend can take a turn now, asked before a send,
/// regenerate or edit writes anything.
library;

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSendNotSent, isModelCompatibleWithConversation;
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show ChatSendRefusal;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRefusalReason;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/user.dart' show User;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart'
    show AsyncValue, AsyncValueExtensions, ProviderContainer;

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

  /// As [modelUnavailable], while its connection is set to Always use
  /// Tailscale, which can't reach it, so that its models could not be read.
  tailscaleNotConnected,
  tailscaleNotInBuild,
  tailscaleNoRoute,

  /// As [modelUnavailable], while its connection's device turned this one away
  /// on the tailnet, so that its models could not be read.
  tailscaleNotAllowed,

  /// As [modelUnavailable], while a list of saved servers could not be read
  /// and the connection may be one set to Always use Tailscale.
  savedServersUnread,

  /// The chat is kept on this device by a Direct connection, and the model is
  /// not one that runs from here ([ChatSendRefusal.directChatOtherModel]).
  directChatOtherModel,

  /// The model is another service's than the chat's: it answers no message
  /// there, or cannot write an answer again (`modelCanRegenerateIn`).
  modelCannotAnswer,

  /// The list of the chat's models could not be read, so nobody can say
  /// whether its model is gone: trying again may do.
  modelsUnread;

  /// Whether it is the model that is missing: another one chosen, or this one
  /// back, and the chat goes on.
  bool get isModelGone => switch (this) {
    modelUnavailable ||
    tailscaleNotConnected ||
    tailscaleNotInBuild ||
    tailscaleNoRoute ||
    tailscaleNotAllowed ||
    savedServersUnread ||
    modelsUnread => true,
    _ => false,
  };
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
  final binding = (ref.read(directModelRegistryProvider) as DirectModelRegistry)
      .resolve(model);
  // Minted for a connection this device holds, but no longer bound to one:
  // not an Open WebUI model, and nothing can answer it.
  final gone = binding == null && hasReservedDirectIdentity(model);
  if (!gone &&
      !isModelCompatibleWithConversation(
        conversation: conversation,
        hasTrustedDirectBinding: binding?.source == DirectModelSource.device,
      )) {
    return ChatBackendNotReady.directChatOtherModel;
  }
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
  if (binding?.source == DirectModelSource.device) return null;
  if (gone) return whyModelIsGone(ref, model.id);
  if (ref.read(reviewerModeProvider) == true) return null;
  return openWebUiSignedIn(ref) ? null : ChatBackendNotReady.openWebUiSignedOut;
}

/// Why no model of [id] is there any more: a Direct one's connection may only
/// be out of reach through Tailscale.
ChatBackendNotReady whyModelIsGone(dynamic ref, String? id) {
  final profile = id == null ? null : DirectModelId.decode(id)?.profileId;
  if (profile == null || !(ref.exists(directModelDiscoveryProvider) as bool)) {
    return ChatBackendNotReady.modelUnavailable;
  }
  final AsyncValue<DirectModelDiscoveryState> found = ref.read(
    directModelDiscoveryProvider,
  );
  return switch (found.value?.alwaysRefused[profile]) {
    null => ChatBackendNotReady.modelUnavailable,
    TailscaleRefusalReason.notInBuild =>
      ChatBackendNotReady.tailscaleNotInBuild,
    TailscaleRefusalReason.noRoute => ChatBackendNotReady.tailscaleNoRoute,
    TailscaleRefusalReason.notAllowed => ChatBackendNotReady.tailscaleNotAllowed,
    TailscaleRefusalReason.savedServersUnread =>
      ChatBackendNotReady.savedServersUnread,
    _ => ChatBackendNotReady.tailscaleNotConnected,
  };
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
  bool? temporary,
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
    temporary: temporary,
  );
}

/// Whether a turn on [model] in [conversation], a new chat when null, belongs
/// to the Open WebUI account: its chat is kept in the account's store, or is a
/// [temporary] one of its models. A new Direct chat does when it syncs with
/// Open WebUI.
bool _belongsToAccount(
  dynamic ref,
  Model model, {
  required Conversation? conversation,
  required bool temporary,
}) {
  if (ref.read(reviewerModeProvider) == true) return false;
  if (conversation != null) {
    return conversationUsesOpenWebUiStorage(conversation);
  }
  if (isHermesModel(model) || isLibreChatModel(model)) return false;
  return !_onDevice(ref, model) ||
      !temporary &&
          ref.read(directHistoryPolicyProvider) ==
              DirectHistoryPolicy.syncWithOpenWebUI &&
          openWebUiSignedIn(ref);
}

/// Whether the turn's chat is a temporary one: [conversation], or a new one as
/// its request says, or else as the app's switch does.
bool _isTemporary(dynamic ref, Conversation? conversation, bool? temporary) =>
    conversation != null
    ? isUnstoredChat(conversation)
    : temporary ?? ref.read(temporaryChatEnabledProvider) == true;

bool _onDevice(dynamic ref, Model model) =>
    (ref.read(directModelRegistryProvider) as DirectModelRegistry)
        .resolve(model)
        ?.source ==
    DirectModelSource.device;

/// How long a turn waits for the account's store to open.
const Duration kAccountStoreOpening = Duration(seconds: 10);

/// Waits until the account a sign-in or a switch just made current is ready for
/// the turn ([OpenWebUiAccountStorageIsolation.opened]): its store is open, for
/// a chat kept there; for a temporary one, which needs no store, it is
/// certified, since until then any chat of the account's is cleared as one that
/// may be another's. Null when the turn is not the account's
/// ([_belongsToAccount]) or the account is ready, so that it goes on at once.
///
/// Afterwards the turn is still what was asked for: the same account at the
/// same address, for one in the app's [openChat] that chat and its folder
/// too, with nothing started or opened in between. Throws
/// [ChatSendNotSent] otherwise, and when the store takes too long; and
/// [ChatBackendNotReadyException] when it could not be opened. A new Direct
/// chat is kept on this device then.
Future<void>? accountStoreForTurn(
  dynamic ref,
  Model model, {
  Conversation? conversation,
  bool? temporary,
  bool openChat = true,
}) {
  final isTemporary = _isTemporary(ref, conversation, temporary);
  if (_accountStore(ref) != null ||
      !(ref.exists(openWebUiAccountStorageIsolationProvider) as bool) ||
      isTemporary && openWebUiAccountStorageIsCertified(ref) ||
      !_belongsToAccount(
        ref,
        model,
        conversation: conversation,
        temporary: isTemporary,
      )) {
    return null;
  }
  List<Object?> asked() => [
    ref.read(apiServiceProvider),
    ref.read(openWebUiAuthSessionEpochProvider),
    if (openChat) ...[
      (ref.read(chatPicksSessionProvider.notifier) as ChatPicksSession)
          .conversation,
      (ref.read(activeConversationProvider) as Conversation?)?.id,
      ref.read(newChatDraftFolderProvider),
    ],
  ];
  final before = asked();
  final isolation = ref.read(
    openWebUiAccountStorageIsolationProvider.notifier,
  ) as OpenWebUiAccountStorageIsolation;
  return () async {
    final opened = await isolation.opened(atMost: kAccountStoreOpening);
    if (opened == null ||
        !const ListEquality<Object?>().equals(asked(), before)) {
      throw ChatSendNotSent('Not sent: its account was not ready, or changed.');
    }
    if (!opened && !_onDevice(ref, model)) throw _storeClosed;
  }();
}

/// Waits, no longer than [kAccountStoreOpening], until the store of the account
/// a sign-in or a switch just made current is open or has failed to open: until
/// then no chat is known to be that account's, and reading one is refused as if
/// it didn't exist. Null when there is nothing to wait for, as in the demo, whose
/// chats are in no store.
Future<bool?>? accountStoreForRead(dynamic ref) {
  if (_accountStore(ref) != null ||
      demoIsOn((provider) => ref.read(provider)) ||
      !(ref.exists(openWebUiAccountStorageIsolationProvider) as bool) ||
      !(ref.read(isAuthenticatedProvider2) as bool)) {
    return null;
  }
  final isolation = ref.read(
    openWebUiAccountStorageIsolationProvider.notifier,
  ) as OpenWebUiAccountStorageIsolation;
  return isolation.opened(atMost: kAccountStoreOpening);
}

/// Waits, no longer than [kAccountStoreOpening], until a process that has just
/// started has the account that is in charge: its saved sign-in is restored, or
/// there is none, and its store is open or has failed to open.
Future<void> accountOfThisStart(ProviderContainer ref) async {
  final over = clock.now().add(kAccountStoreOpening);
  final opens = switch (ref.read(primaryAccountKindProvider)) {
    PrimaryAccountKind.libreChat => _libreChatOpens(ref),
    PrimaryAccountKind.openWebUi => _openWebUiOpens(ref, over),
  };
  try {
    await opens.timeout(kAccountStoreOpening);
  } catch (_) {
    // A start that fails, or takes longer, is the answers' own to tell.
  }
}

Future<void> _libreChatOpens(ProviderContainer ref) async {
  await _until(ref, libreChatSessionProvider, (session) => !session.isLoading);
  if (ref.read(libreChatSessionProvider).value is LibreChatSignedInState) {
    await _until(ref, libreChatDatabaseProvider, (store) => store != null);
  }
}

/// The session is made anew on the way there, which ends one wait
/// ([accountStoreForRead]) and begins the next.
Future<void> _openWebUiOpens(ProviderContainer ref, DateTime over) async {
  await _until(ref, isAuthLoadingProvider2, (loading) => !loading);
  while (clock.now().isBefore(over)) {
    final opening = accountStoreForRead(ref);
    if (opening == null || await opening == false) return;
  }
}

/// Waits until [provider] says something that [suffices], or fails.
Future<void> _until<T>(
  ProviderContainer ref,
  ProviderListenable<T> provider,
  bool Function(T said) suffices,
) async {
  final done = Completer<void>();
  void end() {
    if (!done.isCompleted) done.complete();
  }

  final said = ref.listen<T>(
    provider,
    (_, now) {
      if (suffices(now)) end();
    },
    onError: (_, _) => end(),
    fireImmediately: true,
  );
  await done.future.whenComplete(said.close);
}

/// How long a new chat waits to hear whether its account may keep it.
const Duration kAccountRightsWait = Duration(seconds: 3);

/// Waits, no longer than [kAccountRightsWait], until the account said for the
/// first time in this session what it may do: a new chat that is to be stored,
/// and which it may only have as a temporary one, must not be before that is
/// known. Null when it is
/// known, could not be read, or is nothing to this turn: also once another
/// account took over from the [session] the turn was asked for in.
///
/// Unanswered in time, the chat is kept, as for an account that may.
Future<void>? accountRightsForNewChat(
  dynamic ref,
  Model model,
  Object? session,
) {
  if (session != null &&
          !identical(session, ref.read(openWebUiAuthSessionEpochProvider)) ||
      ref.read(apiServiceProvider) == null ||
      !_belongsToAccount(
        ref,
        model,
        conversation: null,
        temporary: false,
      )) {
    return null;
  }
  final user = ref.read(currentUserProvider2) as User?;
  if (user == null ||
      user.role == 'admin' ||
      accountPermissionsSaid(ref.read) ||
      !(ref.read(userPermissionsProvider) as AsyncValue<Object?>).isLoading) {
    return null;
  }
  return (ref.read(userPermissionsProvider.future) as Future<Object?>)
      .timeout(kAccountRightsWait)
      .then<void>((_) {}, onError: (Object _) {});
}

/// Refuses a turn that belongs in the account's store and has none, so that no
/// chat is made on the server alone. A new Direct chat is kept on this device.
void requireAccountStore(
  dynamic ref,
  Model model, {
  Conversation? conversation,
  bool? temporary,
}) {
  if (_accountStore(ref) != null ||
      !(ref.exists(openWebUiAccountStorageIsolationProvider) as bool) ||
      _onDevice(ref, model) ||
      _isTemporary(ref, conversation, temporary) ||
      !_belongsToAccount(
        ref,
        model,
        conversation: conversation,
        temporary: false,
      )) {
    return;
  }
  throw ref.read(openWebUiDatabaseAccessProvider) ==
          OpenWebUiDatabaseAccessPhase.closed
      ? _storeClosed
      : ChatSendNotSent('Not sent: its account is not ready.');
}

/// A store that could not be opened, which a new sign-in tries again.
const _storeClosed = ChatBackendNotReadyException(
  ChatBackendNotReady.openWebUiSignedOut,
);

AppDatabase? _accountStore(dynamic ref) {
  try {
    return ref.read(appDatabaseProvider) as AppDatabase?;
  } catch (_) {
    return null;
  }
}
