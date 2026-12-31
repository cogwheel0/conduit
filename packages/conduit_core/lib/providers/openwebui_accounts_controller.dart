/// Switching between, adding and signing out of saved Open WebUI accounts.
///
/// [AuthStateManager] owns the session transitions themselves. This is the
/// layer a UI calls: it refuses to cut off a reply that is still being
/// written unless told to, picks which account takes over when the active
/// one is signed out of, and falls back to Hermes or Direct when no Open
/// WebUI account is left.
library;

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/full_sign_outs.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/database/account_storage_isolation.dart'
    show conversationUsesOpenWebUiStorage;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/composer/draft_items.dart'
    show draftItemsProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show
        ComposerDraftContext,
        composerDraftStoreOf,
        resolveComposerDraftContext;
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show callWordsHandedOverProvider, endAccountCallsProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatSessionScope,
        accountChatRunsProvider,
        chatMessagesProvider,
        chatSessionRegistryProvider,
        isChatStreamingProvider,
        localChatGenerationActiveProvider,
        openWebUiReplyStreamingProvider,
        stopAllLibreChatRunsProvider,
        stopGenerationSettledProvider,
        stopOpenWebUiMainResponse,
        stopOpenWebUiMainResponseProvider;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show
        ChatDraftQueue,
        ChatDraftQueueChat,
        chatDraftQueueAccount,
        chatDraftQueueProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/models/conversation.dart' show Conversation;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/answering_chats.dart'
    show answeringChatIdsProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/steady_stopwatch.dart';

export 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef;

enum OpenWebUiAccountChangeResult {
  /// The change happened and the account now active is signed in.
  done,

  /// The change happened; the account now active needs a sign-in.
  needsSignIn,

  /// Nothing to do: the account was already active.
  alreadyActive,

  /// A reply is still being written. Ask, then call again with `force`.
  blockedByActiveReply,
}

/// The chat session scopes still open under this root: an account-wide
/// action reaches each of them as well as the root's own chat.
Iterable<ChatSessionScope> _liveChatScopes(Ref ref) => ref
    .read(chatSessionRegistryProvider)
    .scopes
    .where((scope) => !scope.isDisposed);

/// The chat session scopes whose chat an account owns, which an account
/// change closes ([accountChangeEndsChat]); a chat kept on this device
/// stays open, its reply with it.
Iterable<ChatSessionScope> _accountChatScopes(Ref ref) =>
    _liveChatScopes(ref).where(
      (scope) => accountChangeEndsChat(
        AccountChange.chatsAccount,
        chatOwnerOf(scope.conversation),
      ),
    );

/// Whether the root's open chat is one an account change closes.
bool _rootChatEnds(Ref ref) => accountChangeEndsChat(
  AccountChange.chatsAccount,
  chatOwnerOf(ref.read(activeConversationProvider)),
);

/// Whether a reply is still being written that leaving the active account
/// would cut off: in the root's chat, or in a chat session scope, the change
/// closes. A chat kept on this device stays open and its reply runs on, so
/// it is not counted (nor the on-device generation counter every chat's
/// Direct run shares). Nor is an Open WebUI answer in a chat left meanwhile: its
/// server writes that to its end. Any other in a chat of the account's is
/// ([accountChatRunsProvider]), as the change ends it.
final accountChangeReplyGuardProvider = Provider<bool Function()>((ref) {
  return () {
    try {
      return (_rootChatEnds(ref) && ref.read(isChatStreamingProvider)) ||
          _accountChatScopes(ref)
              .any((scope) => scope.container.read(isChatStreamingProvider)) ||
          ref.read(accountChatRunsProvider)();
    } catch (_) {
      return false;
    }
  };
});

/// Whether a reply is still being written that signing out of everything would cut
/// off: also one in a chat kept on this device, open or not, as those chats and
/// their connections go, too.
final fullSignOutReplyGuardProvider = Provider<bool Function()>((ref) {
  return () {
    try {
      return ref.read(accountChangeReplyGuardProvider)() ||
          ref.read(isChatStreamingProvider) ||
          ref.read(localChatGenerationActiveProvider) ||
          _liveChatScopes(ref)
              .any((scope) => scope.container.read(isChatStreamingProvider));
    } catch (_) {
      return false;
    }
  };
});

/// Whether a reply is arriving through the active Open WebUI account's
/// address, which changing or removing that address cuts off: the open
/// chat's, when it is an Open WebUI chat. Direct, Hermes and on-device
/// replies do not use the address. The host may widen it (Open WebUI replies
/// it tracks in the background).
final addressChangeReplyGuardProvider = Provider<bool Function()>((ref) {
  return () {
    try {
      return (ref.read(isChatStreamingProvider) &&
              conversationUsesOpenWebUiStorage(
                ref.read(activeConversationProvider),
              )) ||
          _liveChatScopes(ref).any(_scopeStreamsOpenWebUi);
    } catch (_) {
      return false;
    }
  };
});

/// The open chat's replies that [addressChangeReplyGuardProvider] reports, by
/// their answers' ids. Those in a [ChatSessionScope] are known by their runs, to
/// what opened it.
final addressChangeRepliesProvider = Provider<Set<String> Function()>((ref) {
  return () => {
    if (conversationUsesOpenWebUiStorage(ref.read(activeConversationProvider)))
      for (final message in ref.read(chatMessagesProvider))
        if (message.role == 'assistant' && message.isStreaming) message.id,
  };
});

/// Whether [scope] streams a reply from the Open WebUI server, by the running
/// turn's transport: a Direct, Apple or Hermes reply in a chat Open WebUI
/// stores is not cut off by its address changing.
bool _scopeStreamsOpenWebUi(ChatSessionScope scope) =>
    scope.container.read(openWebUiReplyStreamingProvider);

/// Stops the reply [addressChangeReplyGuardProvider] reported, once the user
/// has agreed to change the address anyway: the open chat's Open WebUI one,
/// and no Direct, Hermes or on-device run.
final addressChangeStopRepliesProvider = Provider<void Function()>((ref) {
  return () {
    final stops = ref.read(replyStopsProvider)
      ..add(stopOpenWebUiMainResponse(ref));
    // The same stop as the root's, in each scope: it leaves another
    // backend's reply alone.
    for (final scope in _liveChatScopes(ref)) {
      stops.add(scope.container.read(stopOpenWebUiMainResponseProvider)());
    }
  };
});

/// The stops asked for as an account or its address is left, until their
/// servers have answered.
final replyStopsProvider = Provider<ReplyStops>(ReplyStops.new);

/// How long leaving an account waits for the servers whose replies it stops: one
/// that does not answer holds nobody back.
final replyStopLimitProvider = Provider<Duration>(
  (_) => const Duration(seconds: 3),
);

class ReplyStops {
  ReplyStops(this._ref);

  final Ref _ref;
  final _asked = <Future<void>>{};

  void add(Future<Object?> stop) {
    final asked = stop.then<void>((_) {}, onError: (Object _) {});
    _asked.add(asked);
    unawaited(asked.whenComplete(() => _asked.remove(asked)));
  }

  /// Runs [leave], an account's or address's leaving, whose steps may each stop
  /// replies and wait: [answered] waits the limit once in all of it. Part of a
  /// leave already under way, it shares that one's.
  Future<T> inOneLeave<T>(Future<T> Function() leave) async {
    if (_leave != null) return leave();
    final begun = _Leave();
    try {
      return await runZoned(leave, zoneValues: {this: begun});
    } finally {
      // What the leave started, such as a timer, keeps its zone.
      begun.over = true;
    }
  }

  _Leave? get _leave {
    final leave = Zone.current[this] as _Leave?;
    return leave == null || leave.over ? null : leave;
  }

  /// Waited for before the account's connection closes, with which a stop on its
  /// way is lost, and the server writes on. One not answered within the limit is
  /// not waited for again.
  Future<void> answered() async {
    if (_asked.isEmpty) return;
    final asked = {..._asked};
    final waited = (_leave ?? _Leave()).waited;
    final left = _ref.read(replyStopLimitProvider) - waited.elapsed;
    if (left > Duration.zero) {
      waited.start();
      await Future.wait(asked)
          .then<void>((_) {})
          .timeout(left, onTimeout: () {});
      waited.stop();
    }
    _asked.removeAll(asked);
  }
}

class _Leave {
  /// How long it has waited for its stops so far.
  final waited = steadyStopwatch();
  bool over = false;
}

/// Stops the replies [accountChangeReplyGuardProvider] reported, once the
/// user has agreed to leave the account anyway. What closes the account's
/// connection waits for [replyStopsProvider] first.
final accountChangeStopRepliesProvider = Provider<void Function()>((ref) {
  return () {
    // First, or what waits for a reply goes out as it ends, under the account
    // that is being left.
    for (final container in [
      ref.container,
      for (final scope in _accountChatScopes(ref)) scope.container,
    ]) {
      leaveWaitingMessages(container);
    }
    final stops = ref.read(replyStopsProvider);
    // One in a chat kept on this device runs on.
    if (_rootChatEnds(ref)) {
      stops.add(ref.read(stopGenerationSettledProvider)());
    }
    // Each chat session scope's reply too, as the guard counts them.
    for (final scope in _accountChatScopes(ref)) {
      stops.add(scope.container.read(stopGenerationSettledProvider)());
    }
    // LibreChat replies run on in chats not open, which the guard counts.
    stops.add(ref.read(stopAllLibreChatRunsProvider)());
  };
});

/// What waits behind the replies of [container]'s chat is not sent any more
/// unless the user asks for it: its account is left.
void leaveWaitingMessages(ProviderContainer container) {
  if (container.read(chatDraftQueueProvider.exists)) {
    container.read(chatDraftQueueProvider.notifier).leaveAccount();
  }
}

/// The user has signed out of everything: what waits in the app's own chats
/// goes with that, also where the account stays to sign in to again.
void forgetWaitingMessages(ProviderContainer container) {
  if (container.read(chatDraftQueueProvider.exists)) {
    container.read(chatDraftQueueProvider.notifier).forgetAccounts();
  }
  container.read(fullSignOutsProvider).wentThrough();
}

/// A sign-out of everything is over. Unless it [forgetWaitingMessages], it was
/// given up, and what waits stays.
void fullSignOutOver(ProviderContainer container) {
  final signOuts = container.read(fullSignOutsProvider);
  if (!signOuts.isUnderWay) return;
  signOuts.over();
  if (container.read(chatDraftQueueProvider.exists)) {
    container.read(chatDraftQueueProvider.notifier).accountsStay();
  }
}

/// What a change of account does with the messages that wait in the app's own
/// chats: [kept] says that some go to their message boxes
/// ([keepWaitingMessagesProvider]), [lost] that some wait in a temporary chat
/// or another person's, which keep nothing.
final waitingMessagesProvider = Provider<({bool kept, bool lost}) Function()>((
  ref,
) {
  return () => waitingMessagesOf(ref.container);
});

/// [waitingMessagesProvider], of the chats whose queues [container] holds.
({bool kept, bool lost}) waitingMessagesOf(ProviderContainer container) {
  if (!container.read(chatDraftQueueProvider.exists)) {
    return (kept: false, lost: false);
  }
  final leaving = container
      .read(chatDraftQueueProvider)
      .where(
        (queue) =>
            (queue.kind == ChatDraftQueueChat.openWebUi ||
                queue.kind == ChatDraftQueueChat.libreChat) &&
            queue.account == chatDraftQueueAccount(container.read, queue.kind),
      );
  return (
    kept: leaving.any((queue) => !queue.goesWithAccount),
    lost: leaving.any((queue) => queue.goesWithAccount),
  );
}

/// Whether the user is asked before the account is left for another one: a
/// reply would be cut off, or a waiting message lost.
final accountSwitchAsksProvider = Provider<bool Function()>(
  (ref) =>
      () =>
          ref.read(accountChangeReplyGuardProvider)() ||
          ref.read(waitingMessagesProvider)().lost,
);

/// How long a chat that is just being made has to be stored, for what waits in
/// it to go to its message box.
@visibleForTesting
const newChatStoredLimit = Duration(seconds: 3);

String _scopedChatOf(ChatDraftQueue queue) => ChatStorageIdentity(
  rawId: queue.chatId,
  storage: queue.kind == ChatDraftQueueChat.libreChat
      ? ChatStorageKind.libreChat
      : ChatStorageKind.openWebUi,
).scopedId;

/// Where the draft of [queue]'s chat lies.
ComposerDraftContext _draftOf(
  ProviderContainer container,
  ChatDraftQueue queue,
) => resolveComposerDraftContext(
  container.read,
  active: withChatStorageProvenance(
    Conversation(
      id: queue.chatId,
      title: '',
      createdAt: clock.now(),
      updatedAt: clock.now(),
    ),
    ChatStorageIdentity.parse(_scopedChatOf(queue)).storage!,
  ),
  selected: null,
  pendingFolderId: null,
  temporaryEnabled: false,
);

/// Whether [queue]'s chat, which is not stored, is just being made: it is open,
/// or answered. One deleted elsewhere is neither.
bool _isBeingMade(ProviderContainer container, ChatDraftQueue queue) {
  final open = container.read(activeConversationProvider);
  if (open != null && conversationMatchesScopedId(open, _scopedChatOf(queue))) {
    return true;
  }
  final answering = container.read(answeringChatIdsProvider);
  return answering.contains(_scopedChatOf(queue)) ||
      queue.kind == ChatDraftQueueChat.openWebUi &&
          answering.contains(queue.chatId);
}

/// Runs [keep] for [queueId]'s chat, again once that is stored: a new chat has
/// its id, and a message can wait in it, before that. False where the chat was
/// deleted, which alone has no box. Throws what [keep] does otherwise.
Future<bool> _keepInStoredChat(
  Ref ref,
  String queueId,
  Future<void> Function(ChatDraftQueue queue) keep,
) async {
  final container = ref.container;
  final over = Completer<void>();
  final limit = Timer(newChatStoredLimit, over.complete);
  try {
    for (var stored = false; ;) {
      // As it is now: a new chat gets its server's id meanwhile.
      final queue = container
          .read(chatDraftQueueProvider)
          .where((queue) => queue.id == queueId)
          .firstOrNull;
      if (queue == null) return false;
      final database = container.read(
        queue.kind == ChatDraftQueueChat.libreChat
            ? libreChatDatabaseProvider
            : appDatabaseProvider,
      );
      final store = database == null
          ? null
          : composerDraftStoreOf(ref, database);
      // Before it is looked for, so that none comes in between.
      final changed = store?.chatsChanged.then<void>((_) {}, onError: (_) {});
      try {
        await keep(queue);
        return true;
      } on StateError {
        if (changed == null) rethrow;
        final deleted = await store!.chatDeleted(queue.chatId);
        if (deleted ?? !_isBeingMade(container, queue)) return false;
        if (stored || over.isCompleted) rethrow;
        stored = deleted != null;
        if (stored) {
          container
              .read(draftItemsProvider)
              .readFor(_scopedChatOf(queue), _draftOf(container, queue));
        } else {
          await Future.any([changed, over.future]);
        }
      }
    }
  } finally {
    limit.cancel();
  }
}

/// Puts what waits in the chats of the account that is about to be left into
/// their message boxes, where it is again with the account. Not to be left if
/// that fails. For the app's own chat, whose host keeps [draftItemsProvider]
/// alive.
final keepWaitingMessagesProvider = Provider<Future<void> Function()>((ref) {
  return () async {
    final container = ref.container;
    // What a call still has waits like the rest.
    container.read(endAccountCallsProvider)(AccountChange.chatsAccount);
    await Future.wait([...container.read(callWordsHandedOverProvider)]);
    if (!container.read(chatDraftQueueProvider.exists) ||
        !container.read(draftItemsProvider.exists)) {
      return;
    }
    final queues = container.read(chatDraftQueueProvider.notifier);
    await queues.keepAll((queue, files) async {
      final instead = await queues.keptOf(queue);
      return _keepInStoredChat(ref, queue.id, (chat) async {
        final lost = await container
            .read(draftItemsProvider)
            .append(
              _scopedChatOf(chat),
              texts: [for (final draft in queue.drafts) draft.text],
              files: files,
              beside: [
                for (final draft in queue.drafts) ...draft.contextAttachments,
              ],
              instead: instead,
            );
        if (lost.isNotEmpty) {
          DebugLogger.warning(
            'waiting-files-not-kept',
            scope: 'auth/accounts',
            data: {'count': lost.length},
          );
        }
      });
    });
  };
});

/// Called after the active Open WebUI account changed, with the new one (or
/// null), for the host to follow. Posted notifications stay: each opens in
/// the account that posted it.
final hostActiveAccountChangedProvider = Provider<void Function(String?)>(
  (ref) => (_) {},
);

/// The account that had the chats when adding an Open WebUI one began, while
/// that flow is open; null otherwise, and for a first account.
///
/// Adding an account runs through sign-in screens the router normally keeps
/// a signed-in user away from. While the account named here is still the
/// active one, the router leaves the flow alone; once the new account is
/// active, ordinary routing takes over and lands it in chat.
final accountAdditionOriginProvider =
    NotifierProvider<AccountAdditionOrigin, PrimaryAccountRef?>(
      AccountAdditionOrigin.new,
    );

class AccountAdditionOrigin extends Notifier<PrimaryAccountRef?> {
  /// How many additions have begun, so one that began later is told apart
  /// from the one before it.
  int _begun = 0;

  @override
  PrimaryAccountRef? build() => null;

  /// One begun from the same account is another addition.
  @override
  bool updateShouldNotify(
    PrimaryAccountRef? previous,
    PrimaryAccountRef? next,
  ) => true;

  void begin(PrimaryAccountRef from) {
    _begun++;
    state = from.id == null ? null : from;
  }

  /// Ends the flow begun from [from], unless another has begun.
  void end(PrimaryAccountRef? from) {
    if (state == from) state = null;
  }

  /// Ends, once called, the addition in progress now, unless another has
  /// begun by then -- even from the same account, which [end] cannot tell
  /// apart. For the page an addition opened: it can go after the next
  /// addition has begun.
  void Function() endLater() {
    final begun = _begun;
    return () {
      if (ref.mounted && _begun == begun) state = null;
    };
  }

  /// Whether the addition in progress now still is, for work it started:
  /// false once it ends, and still false if another begins after it.
  bool Function() stillInProgress() {
    final begun = _begun;
    return () => ref.mounted && _begun == begun && state != null;
  }
}

/// The account the addition in progress made, the only one Cancel may remove:
/// another can be in use by then. Null until it is made, and for an addition
/// that signs in to an account saved before.
final addedAccountProvider = NotifierProvider<AddedAccount, AddedAccountRef?>(
  AddedAccount.new,
);

/// [putAway]: Cancel put it away and could not remove it yet; pressed again, it
/// goes on from there.
typedef AddedAccountRef = ({String id, bool putAway});

class AddedAccount extends Notifier<AddedAccountRef?> {
  @override
  AddedAccountRef? build() {
    ref.watch(accountAdditionOriginProvider);
    return null;
  }

  void set(String accountId, {bool putAway = false}) =>
      state = (id: accountId, putAway: putAway);

  void clear() => state = null;
}

/// Whether the active account is a sign-in started for an added account that
/// can be left: it is the one the addition in progress made, it never signed
/// in, and there is one to go back to: the LibreChat account that has the
/// chats, or another one still signed in. Sign-in screens offer Cancel instead
/// of Back then. Never signed in is not enough on its own: an account carried
/// over from before accounts existed may not know its user.
final pendingSignInAbandonableProvider = FutureProvider<bool>((ref) async {
  final origin = ref.watch(accountAdditionOriginProvider);
  final added = ref.watch(addedAccountProvider);
  if (origin == null || added == null) return false;
  final entries = await ref.watch(openWebUiAccountsProvider.future);
  final active = entries.where((entry) => entry.isActive).firstOrNull;
  final inCharge = ref.watch(primaryAccountProvider);
  final libreChat = inCharge.kind == PrimaryAccountKind.libreChat;
  if (active == null) {
    return libreChat && inCharge.id != null && added.putAway;
  }
  if (active.id != added.id ||
      active.account.userId != null ||
      active.hasSession) {
    return false;
  }
  if (libreChat) return inCharge.id != null;
  return entries.any((entry) => !entry.isActive && entry.hasSession);
});

/// Whether a change of who has the chats is under way, each one a step of
/// `PrimaryAccountSwitcher`'s queue: on the way nobody can be in charge, which
/// is nobody's choice.
final accountChangeUnderWayProvider =
    NotifierProvider<AccountChangeUnderWay, bool>(AccountChangeUnderWay.new);

class AccountChangeUnderWay extends Notifier<bool> {
  @override
  bool build() => false;

  Future<T> during<T>(Future<T> Function() change) async {
    state = true;
    try {
      return await change();
    } finally {
      if (ref.mounted) state = false;
    }
  }
}

final openWebUiAccountsControllerProvider =
    Provider<OpenWebUiAccountsController>(OpenWebUiAccountsController.new);

class OpenWebUiAccountsController {
  OpenWebUiAccountsController(this._ref);

  final Ref _ref;

  /// The account change last started. Each starts once the one before it
  /// has finished: a switch landing while a sign-out waits on its server
  /// would leave the sign-out acting on an active account it read before.
  Future<void> _lastChange = Future<void>.value();

  /// The registry can already have dropped the old account while the
  /// active server is still resolving. Observers that publish a list wait
  /// for the handover to settle before taking their snapshot.
  Future<void> get settled => _lastChange;

  Future<T> _afterLastChange<T>(Future<T> Function() change) {
    final result = _lastChange.then((_) => change());
    _lastChange = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }

  /// Makes [accountId] the active account.
  ///
  /// [stillFrom] is asked at the change's turn, once the changes before it
  /// are done, and again after the active account is read: whether the
  /// account the switch was asked over is still the one in charge. False
  /// switches nothing and throws [AccountChangeSuperseded].
  Future<OpenWebUiAccountChangeResult> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) => _afterLastChange(
    () => _switchTo(accountId, force: force, stillFrom: stillFrom),
  );

  Future<OpenWebUiAccountChangeResult> _switchTo(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  }) async {
    void requireFrom() {
      if (!(stillFrom?.call() ?? true)) {
        throw const AccountChangeSuperseded();
      }
    }

    requireFrom();
    final activeId = await _activeAccountId();
    requireFrom();
    if (activeId == accountId) {
      // Signed out, it goes to auth, which takes up a session it still has.
      final auth = _ref.read(authStateManagerProvider).asData?.value;
      if (auth == null || auth.isAuthenticated) {
        return OpenWebUiAccountChangeResult.alreadyActive;
      }
      final signedIn = await _ref
          .read(authStateManagerProvider.notifier)
          .switchToAccount(accountId);
      // Its session may have been taken up: the list shows it signed in.
      _ref.invalidate(openWebUiAccountsProvider);
      return signedIn
          ? OpenWebUiAccountChangeResult.done
          : OpenWebUiAccountChangeResult.needsSignIn;
    }
    if (!force && _ref.read(accountSwitchAsksProvider)()) {
      return OpenWebUiAccountChangeResult.blockedByActiveReply;
    }
    // Before a reply is stopped: failing, it leaves everything as it is, but
    // for a call, which is over by then and whose words wait.
    await _ref.read(keepWaitingMessagesProvider)();
    requireFrom();
    if (!_mayLeaveActiveAccount(force)) {
      return OpenWebUiAccountChangeResult.blockedByActiveReply;
    }
    await _ref.read(replyStopsProvider).answered();
    requireFrom();
    final signedIn = await _ref
        .read(authStateManagerProvider.notifier)
        .switchToAccount(accountId);
    await _ref
        .read(openWebUiAccountSummariesProvider.notifier)
        .touch(accountId);
    _afterActiveAccountChanged(accountId);
    return signedIn
        ? OpenWebUiAccountChangeResult.done
        : OpenWebUiAccountChangeResult.needsSignIn;
  }

  /// Signs out of [accountId] and removes it, with its local data.
  ///
  /// When it is the active account the most recently used remaining one
  /// takes over, preferring one that is still signed in. With none left the
  /// app carries on with Hermes or Direct when either is usable, and goes
  /// back to choosing a backend otherwise.
  Future<OpenWebUiAccountChangeResult> signOut(
    String accountId, {
    bool force = false,
  }) => _afterLastChange(() => _signOut(accountId, force: force));

  Future<OpenWebUiAccountChangeResult> _signOut(
    String accountId, {
    required bool force,
  }) async {
    final activeId = await _activeAccountId();
    final isActive = activeId == accountId;
    if (isActive) {
      if (!_mayLeaveActiveAccount(force, deletes: true)) {
        return OpenWebUiAccountChangeResult.blockedByActiveReply;
      }
      await _ref.read(replyStopsProvider).answered();
    }
    // Picked even for an account that is not active: a sign-in can make it
    // active while its server is asked to end the session, and it is then
    // signed out of as the active account. For one that is not, picking is
    // best effort: removing it needs no other account's session.
    String? next;
    try {
      next = await _nextAccountAfter(accountId);
    } catch (error) {
      if (isActive) rethrow;
      DebugLogger.warning(
        'next-account-read-failed',
        scope: 'auth/accounts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    // Leaving the last account, the backend that carries on takes over
    // before it goes: routing reads again as soon as auth publishes the
    // sign-out, and Open WebUI in charge with no account opens a sign-in for
    // the account just left. Anything but a clean exit puts Open WebUI back.
    final backendBefore = _ref.read(preferredBackendProvider);
    final carryOn = isActive && next == null
        ? await _backendWithoutOpenWebUi(stillActive: accountId)
        : null;
    final handedOver = carryOn != null && carryOn != backendBefore;
    var leftOpenWebUi = false;
    try {
      // Inside: the backend is in charge before its write lands, and one that
      // fails is put back too.
      if (handedOver) await _preferBackend(carryOn);
      final signedIn = await _ref
          .read(authStateManagerProvider.notifier)
          .signOutAccount(accountId, thenActivate: next);
      notifyHostSignedOut(_ref, accountId);
      // Read again: the sign-out waited on the server, and what is active
      // now is what it left, or what a sign-in made active meanwhile.
      final String? now;
      try {
        now = await _activeAccountId();
      } catch (error, stackTrace) {
        // The sign-out is done; with the account now in use unknown, nothing
        // else changes on its behalf, the backend least of all.
        DebugLogger.error(
          'active-account-read-failed',
          scope: 'auth/accounts',
          error: error,
          stackTrace: stackTrace,
        );
        _ref.invalidate(openWebUiAccountsProvider);
        return signedIn
            ? OpenWebUiAccountChangeResult.done
            : OpenWebUiAccountChangeResult.needsSignIn;
      }
      if (now == activeId) {
        _ref.invalidate(openWebUiAccountsProvider);
        return OpenWebUiAccountChangeResult.done;
      }
      if (now == null) {
        leftOpenWebUi = true;
        // Not known to be the last account before: decided now.
        if (carryOn == null) {
          final fallback = await _backendWithoutOpenWebUi(stillActive: null);
          if (fallback != null) await _preferBackend(fallback);
        }
        _afterActiveAccountChanged(null);
      } else if (now == next) {
        await _ref
            .read(openWebUiAccountSummariesProvider.notifier)
            .touch(next!);
        _afterActiveAccountChanged(next);
      } else {
        // Another account became active on its own; it is left alone.
        _ref.invalidate(openWebUiAccountsProvider);
      }
      return signedIn
          ? OpenWebUiAccountChangeResult.done
          : OpenWebUiAccountChangeResult.needsSignIn;
    } finally {
      if (handedOver && !leftOpenWebUi) await _preferBackend(backendBefore);
    }
  }

  /// Leaves a sign-in started for an added account without finishing it.
  ///
  /// Only an account that never signed in -- no proven user, no session --
  /// is dropped, and only when another account can take over: the most
  /// recently used one that is still signed in. Returns whether it did.
  Future<bool> abandonPendingSignIn() {
    // Which addition is left is decided now, not when its turn comes: one
    // begun meanwhile -- after Cancel was pressed twice, say -- is not it,
    // even from the same account.
    final stillInProgress = _ref
        .read(accountAdditionOriginProvider.notifier)
        .stillInProgress();
    return _afterLastChange(() => _abandonPendingSignIn(stillInProgress));
  }

  /// Drops [accountId], whose sign-in never finished, whoever is there beside it:
  /// signed-out accounts, or none. The demo needs nobody to take over. False where a
  /// sign-in reached it meanwhile, which storage decides as it removes it.
  Future<bool> dropPendingAccount(String accountId) => _afterLastChange(
    () async {
      if (_signedIn() || await _activeAccountId() != accountId) return false;
      return _leavePending(
        accountId,
        thenActivate: await _nextAccountAfter(accountId),
      );
    },
  );

  Future<bool> _abandonPendingSignIn(bool Function() stillInProgress) async {
    if (!stillInProgress()) return false;
    // Only the account the addition made is left: one carried over from before
    // accounts existed can look the same, and leaving it would delete its data.
    final origin = _ref.read(accountAdditionOriginProvider);
    if (origin == null) return false;
    // The cached list can trail a sign-in that just finished; auth cannot.
    if (_signedIn()) return false;
    final activeId = await _activeAccountId();
    if (activeId == null || activeId != _ref.read(addedAccountProvider)?.id) {
      return false;
    }
    final entries = await _ref.read(openWebUiAccountsProvider.future);
    final active = entries.where((entry) => entry.id == activeId).firstOrNull;
    if (active == null || active.account.userId != null || active.hasSession) {
      return false;
    }
    // Back to the account the addition began from while it is signed in,
    // even when another was used since; else to the one used last.
    final before = entries
        .where(
          (entry) =>
              origin == PrimaryAccountRef.openWebUi(entry.id) &&
              entry.hasSession,
        )
        .firstOrNull;
    final next = before?.id ?? await _nextAccountAfter(activeId);
    if (next == null ||
        !entries.any((entry) => entry.id == next && entry.hasSession)) {
      return false;
    }
    // The sign-in can finish while the next account is chosen. Checked last,
    // with nothing awaited between this and leaving starting: an account
    // that signed in is never abandoned.
    if (await _activeAccountId() != activeId ||
        _signedIn() ||
        !stillInProgress()) {
      return false;
    }
    return _leavePending(activeId, thenActivate: next);
  }

  /// Removes [accountId], which has no session, for [next] to take over.
  Future<bool> _leavePending(
    String accountId, {
    required String? thenActivate,
  }) async {
    final next = thenActivate;
    // Not signed out of: it has no session for its server to end, and asking
    // would leave a window for one to land and be revoked. Storage checks
    // once more as it removes the account, and refuses one a sign-in reached.
    final bool left;
    try {
      left = await _ref
          .read(authStateManagerProvider.notifier)
          .abandonPendingAccount(accountId, thenActivate: next);
    } catch (error, stackTrace) {
      // What storage did is not known: the list is read again, as when it
      // refuses, and the caller hears only that the account was not left.
      DebugLogger.error(
        'abandon-pending-sign-in-failed',
        scope: 'auth/accounts',
        error: error,
        stackTrace: stackTrace,
      );
      _ref.invalidate(openWebUiAccountsProvider);
      return false;
    }
    if (!left) {
      _ref.invalidate(openWebUiAccountsProvider);
      return false;
    }
    // Read again, as a sign-out does: a sign-in can make another account
    // active while auth settles, and that one is left alone.
    final String? now;
    try {
      now = await _activeAccountId();
    } catch (error, stackTrace) {
      // Left already: the list, read again, shows what is active.
      DebugLogger.error(
        'abandon-active-read-failed',
        scope: 'auth/accounts',
        error: error,
        stackTrace: stackTrace,
      );
      _ref.invalidate(openWebUiAccountsProvider);
      return true;
    }
    if (now == next) {
      if (next != null) {
        await _ref.read(openWebUiAccountSummariesProvider.notifier).touch(next);
      }
      _afterActiveAccountChanged(next);
    } else {
      _ref.invalidate(openWebUiAccountsProvider);
    }
    return true;
  }

  bool _signedIn() =>
      _ref.read(authStateManagerProvider).asData?.value.isAuthenticated ??
      false;

  Future<String?> _activeAccountId() =>
      _ref.read(optimizedStorageServiceProvider).getEffectiveActiveServerId();

  /// Whether the active account may be left now. If so its replies are stopped
  /// and its voice calls end.
  bool _mayLeaveActiveAccount(bool force, {bool deletes = false}) {
    if (!force && _ref.read(accountChangeReplyGuardProvider)()) return false;
    _ref.read(endAccountCallsProvider)(
      AccountChange.openWebUiSession,
      deletes: deletes,
    );
    if (force) {
      try {
        _ref.read(accountChangeStopRepliesProvider)();
      } catch (error, stackTrace) {
        DebugLogger.error(
          'account-change-stop-replies-failed',
          scope: 'auth/accounts',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return true;
  }

  Future<String?> _nextAccountAfter(String accountId) async {
    final entries = await _ref.read(openWebUiAccountsProvider.future);
    final candidates = entries.where((entry) => entry.id != accountId).toList()
      ..sort((a, b) {
        if (a.hasSession != b.hasSession) return a.hasSession ? -1 : 1;
        final aUsed = a.summary.lastUsedAt;
        final bUsed = b.summary.lastUsedAt;
        if (aUsed == null || bUsed == null) {
          return (bUsed == null ? 0 : 1) - (aUsed == null ? 0 : 1);
        }
        return bUsed.compareTo(aUsed);
      });
    return candidates.firstOrNull?.id;
  }

  /// The backend that carries on once Open WebUI has no account, or null to
  /// leave the one in use: decided only while [stillActive] is the active
  /// account.
  Future<PreferredBackend?> _backendWithoutOpenWebUi({
    required String? stillActive,
  }) async {
    // With LibreChat owning the Chats tab, Open WebUI was parked, not left:
    // losing its last account changes nothing about which backend is in use.
    if (_ref.read(preferredBackendProvider) == PreferredBackend.libreChat) {
      return null;
    }
    // Direct comes before Hermes: Hermes joins a Direct primary, while
    // Hermes-only mode hides every Direct provider.
    // The synchronous view can still be loading with no value, which would
    // send a user who has usable Direct profiles back to backend selection.
    // Only the device's count: those the account's server stores go with it.
    var hasUsableDirect = false;
    try {
      final direct = await _ref.read(
        deviceDirectConnectionProfilesFutureProvider.future,
      );
      hasUsableDirect = direct.any((profile) => profile.isUsable);
    } catch (error) {
      DebugLogger.warning(
        'direct-profiles-unavailable',
        scope: 'auth/accounts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    final fallback = hasUsableDirect
        ? PreferredBackend.direct
        : _ref.read(hermesConfigProvider).isUsable
        ? PreferredBackend.hermes
        : PreferredBackend.unset;
    // A sign-in can have made another account active while this waited; the
    // app stays on Open WebUI then, and when that cannot be read.
    try {
      if (await _activeAccountId() != stillActive) return null;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'active-account-read-failed',
        scope: 'auth/accounts',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
    return fallback;
  }

  Future<void> _preferBackend(PreferredBackend backend) =>
      _ref.read(preferredBackendProvider.notifier).set(backend);

  void _afterActiveAccountChanged(String? accountId) {
    _ref.invalidate(openWebUiAccountsProvider);
    try {
      _ref.read(hostActiveAccountChangedProvider)(accountId);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'host-account-change-hook-failed',
        scope: 'auth/accounts',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

/// Folds a sign-in into the existing account of the same user.
///
/// Signing in on an added account as someone who already has an account on
/// that server would otherwise leave two accounts for one person, with the
/// local data in the older one. The host keeps this mounted for the life of
/// the app.
final openWebUiDuplicateAccountReconcilerProvider = Provider<void>((ref) {
  var reconciling = false;
  // A sign-in published while another was being reconciled. Checked once
  // that one is done: it would otherwise stay a duplicate for good.
  ({AuthState auth, String sessionAccountId})? deferred;
  // The sign-in being reconciled, and the last one whose merge failed. A
  // failed merge puts the session back, publishing it again; taken for a
  // new sign-in, it would be merged again, and fail again, without end.
  String? current;
  String? failed;
  String key(AuthState auth, String sessionAccountId) =>
      '$sessionAccountId\u0000${openWebUiSessionKey(auth.token)}';

  Future<void> reconcile(AuthState auth, String sessionAccountId) async {
    final user = auth.user!;
    final attempt = key(auth, sessionAccountId);
    var done = false;
    reconciling = true;
    current = attempt;
    try {
      final storage = ref.read(optimizedStorageServiceProvider);
      final registry = await storage.getOpenWebUiRegistryStrict();
      final active = registry.account(sessionAccountId);
      if (active == null) return;
      final existing = registry
          .accountsOn(active.serverId)
          .where(
            (account) => account.id != active.id && account.userId == user.id,
          )
          .firstOrNull;
      if (existing == null) return;
      final current = ref.read(authStateManagerProvider).asData?.value;
      if (!sameOpenWebUiSession(current?.token, auth.token)) return;
      DebugLogger.log('duplicate-account-merged', scope: 'auth/accounts');
      // The addition this sign-in finishes, taken before the merge: that
      // account is active again while its leftovers are cleared, and another
      // addition can begin from it meanwhile.
      final addition = ref.read(accountAdditionOriginProvider.notifier);
      final fromExisting =
          ref.read(accountAdditionOriginProvider) ==
          PrimaryAccountRef.openWebUi(existing.id);
      final endAddition = addition.endLater();
      final merged = await ref
          .read(authStateManagerProvider.notifier)
          .mergeActiveAccountInto(
            existing.id,
            expectedSourceAccountId: sessionAccountId,
            expectedToken: auth.token,
          );
      if (!merged) {
        failed = attempt;
        return;
      }
      done = true;
      // An addition signed in as the user of the account it began from lands
      // back in that account. The sign-in is done, but with that account
      // active again the router took the addition for still running and
      // kept the finished sign-in on screen.
      if (fromExisting) endAddition();
      await ref
          .read(openWebUiAccountSummariesProvider.notifier)
          .touch(existing.id);
      ref.invalidate(openWebUiAccountsProvider);
      ref.read(hostActiveAccountChangedProvider)(existing.id);
    } catch (error, stackTrace) {
      failed = attempt;
      DebugLogger.error(
        'duplicate-account-merge-failed',
        scope: 'auth/accounts',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (done) failed = null;
      current = null;
      reconciling = false;
      final next = deferred;
      deferred = null;
      if (next != null && ref.mounted) {
        unawaited(reconcile(next.auth, next.sessionAccountId));
      }
    }
  }

  ref.listen<AsyncValue<AuthState>>(authStateManagerProvider, (previous, next) {
    final auth = next.asData?.value;
    if (auth == null || !auth.isAuthenticated || auth.user == null) return;
    final before = previous?.asData?.value;
    if (before != null &&
        before.isAuthenticated &&
        sameOpenWebUiSession(before.token, auth.token)) {
      return;
    }
    // Read synchronously, at publication: the active account is then the one
    // this session belongs to. Anything read after an await may already be
    // the next account of a switch in progress.
    final sessionAccountId = PreferencesStore.getString(
      PreferenceKeys.activeServerId,
    );
    if (sessionAccountId == null || sessionAccountId.isEmpty) return;
    final published = key(auth, sessionAccountId);
    if (published == current || published == failed) return;
    if (reconciling) {
      deferred = (auth: auth, sessionAccountId: sessionAccountId);
      return;
    }
    unawaited(reconcile(auth, sessionAccountId));
  });
});
