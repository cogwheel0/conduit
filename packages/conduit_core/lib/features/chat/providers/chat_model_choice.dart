import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelDiscoveryProvider, directModelRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider, hermesDesktopModelsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatSendOwner,
        captureChatSendOwner,
        chatMessagesProvider,
        chatSendOwnerIsCurrent,
        isChatStreamingProvider;
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The model a stored chat that saved [modelId] runs on when it opens, so
/// it keeps its own model even after an admin hid it from the picker. Open
/// WebUI stores a direct model by its provider-facing id: the trusted direct
/// model with that id wins over a server model of the same id. Null when no
/// model of that id is offered, or once [isCurrent] says the answer is no
/// longer wanted: the selection then stays as it is. Not for a coding agent,
/// which its terminal offers.
Future<Model?> modelSavedWithChat(
  T Function<T>(ProviderListenable<T> provider) read,
  String modelId, {
  bool Function()? isCurrent,
  bool waitForLibreChat = true,
}) => _offeredModel(
  read,
  modelId,
  isCurrent: isCurrent,
  byWireId: true,
  waitForLibreChat: waitForLibreChat,
);

/// The model [modelId] names: listed, else hidden from the picker but still
/// offered. With [byWireId], a trusted direct model Open WebUI stores by
/// that provider-facing id comes before a model whose own id it is.
Future<Model?> _offeredModel(
  T Function<T>(ProviderListenable<T> provider) read,
  String modelId, {
  required bool byWireId,
  required bool waitForLibreChat,
  bool Function()? isCurrent,
}) async {
  bool current() => isCurrent?.call() ?? true;
  final registry = read(directModelRegistryProvider);
  final api = read(apiServiceProvider);
  Model? listedIn(List<Model> models) =>
      (byWireId ? registry.resolveOpenWebUiWireModel(models, modelId) : null) ??
      models.where((model) => model.id == modelId).firstOrNull;
  // Already listed: found with no wait, whatever else is loading.
  final now = read(modelsProvider).value;
  if (now != null) {
    if (listedIn(now) case final found?) return found;
  }
  // The list does not wait for LibreChat's catalog: with LibreChat in
  // charge and its catalog still on its way, a chat saved on one of its
  // models is looked for once it has arrived, as a send waits for it
  // ([modelForUnpickedSend]). Only then can the wait change the answer.
  if (read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat &&
      !read(libreChatModelCatalogProvider).hasValue) {
    if (!waitForLibreChat) return null;
    try {
      await read(libreChatModelCatalogProvider.future);
    } catch (_) {
      // A refresh that failed keeps the models it last listed.
    }
    if (!current()) return null;
  }
  // Not in the list is no answer while its connection is still being read. A
  // picker's list, which does not wait for LibreChat, does not wait here.
  final onDevice = DirectModelId.decode(modelId) != null;
  if (onDevice && waitForLibreChat) {
    await read(_directConnectionsReadProvider)();
    if (!current()) return null;
  }
  if (modelId.startsWith(kHermesModelIdPrefix) &&
      waitForLibreChat &&
      read(hermesConfigProvider).isUsable) {
    final offered = await read(hermesDesktopModelsProvider.future);
    if (!current()) return null;
    final model = offered.where((model) => model.id == modelId).firstOrNull;
    if (model != null) return model;
  }
  final List<Model> visible = await read(modelsProvider.future);
  if (!current()) return null;
  final listed = listedIn(visible);
  // A locally minted direct model lives only in the list and is never
  // replaced by an untrusted server object with the same id.
  if (listed != null || api == null || onDevice) return listed;
  final lookups = read(_hiddenModelLookupsProvider);
  final known = lookups[modelId];
  if (known != null && identical(known.listed, visible)) return known.model;
  final all = await api.getModels(includeHidden: true);
  if (!current()) return null;
  final model = all.where((model) => model.id == modelId).firstOrNull;
  // Kept against the list it was looked past, and only while that list
  // stands: one published meanwhile may list the model now.
  if (identical(read(modelsProvider).value, visible)) {
    lookups[modelId] = (listed: visible, model: model);
  }
  return model;
}

/// Completes once the Direct connections have been read: the first time, and
/// again behind the models restored from the last run.
final _directConnectionsReadProvider = Provider<Future<void> Function()>((ref) {
  // Through the container: Riverpod pauses the listeners of a provider
  // nothing listens to.
  final container = ref.container;
  return () async {
    await container.read(directModelDiscoveryProvider.future);
    final done = Completer<void>();
    final reading = container.listen(directModelDiscoveryProvider, (_, next) {
      if (done.isCompleted) return;
      if (next.hasError ||
          !(next.isLoading || (next.value?.isRefreshing ?? false))) {
        done.complete();
      }
    }, fireImmediately: true);
    try {
      await done.future;
    } finally {
      reading.close();
    }
  };
});

/// What [modelSavedWithChat] found past the list, per model id, with the
/// list it was looked past: the server is asked again once that list
/// changes. Another server or account starts over.
final _hiddenModelLookupsProvider =
    Provider<Map<String, ({List<Model> listed, Model? model})>>((ref) {
      ref.watch(apiServiceProvider);
      return <String, ({List<Model> listed, Model? model})>{};
    });

/// The model [id] names for a turn, a control or a setting: a listed one,
/// or one the server hides from the picker but still offers
/// ([modelSavedWithChat]): a chat saved on it runs on it, as mobile's
/// selection keeps it. Null for one the server no longer offers, even when
/// it is still selected, or once [isCurrent] says the answer is no longer
/// wanted. A coding agent is named by its terminal, not here. The id is
/// the model's own: a direct model is named by its `direct:` id, never by
/// the provider-facing id a server model may share.
Future<Model?> modelForId(
  T Function<T>(ProviderListenable<T> provider) read,
  String id, {
  bool Function()? isCurrent,
  bool waitForLibreChat = true,
}) => _offeredModel(
  read,
  id,
  isCurrent: isCurrent,
  byWireId: false,
  waitForLibreChat: waitForLibreChat,
);

/// The model the user last picked in an open chat, with the ids of the
/// prompts the chat held then. Open WebUI 0.12.5 regenerates an answer with
/// the model picked now; Conduit's comparisons are per turn, so an answer of
/// a multi-model turn keeps its own model unless a model was picked after
/// that turn was sent. Prompts are named rather than answers, which
/// regenerating replaces, or counted, which deleting a turn changes.
typedef ChatModelPick = ({
  String chatId,
  String modelId,
  Set<String> promptIds,
});

final chatModelPickProvider =
    NotifierProvider<ChatModelPickNotifier, ChatModelPick?>(
      ChatModelPickNotifier.new,
    );

class ChatModelPickNotifier extends Notifier<ChatModelPick?> {
  /// A pick belongs to the account that made it: another account, or the
  /// same one signed in again, starts without one.
  @override
  ChatModelPick? build() {
    ref
      ..watch(currentUserProvider2.select((user) => user?.id))
      ..watch(openWebUiAuthSessionEpochProvider);
    return null;
  }

  void record({
    required String chatId,
    required String modelId,
    required Set<String> promptIds,
  }) {
    state = (chatId: chatId, modelId: modelId, promptIds: promptIds);
  }

  /// Forgets the pick made in chat [chatId], once the chat shows another
  /// branch: the turns it counted are that branch's no more.
  void forget(String chatId) {
    if (state?.chatId == chatId) state = null;
  }
}

/// A saved chat can only cross the LibreChat boundary by starting a new chat.
bool chatAcceptsModel(Conversation? chat, Model model) =>
    chat == null || isLibreChatConversation(chat) == isLibreChatModel(model);

List<Model> chatPickerModels(Conversation? chat, List<Model> models) =>
    chat == null
    ? models
    : models.where((model) => chatAcceptsModel(chat, model)).toList();

bool chatModelMentionsAvailable(Conversation? chat, Model? selected) =>
    !isLibreChatConversation(chat) &&
    (selected == null || !isLibreChatModel(selected));

/// LibreChat records a model with a turn. Only Open WebUI receives a
/// separate model-list update when a choice is made.
bool chatModelPickPersists(Conversation chat, Model model, String? userId) =>
    !isTemporaryChat(chat.id) &&
    conversationUsesOpenWebUiStorage(chat) &&
    !isLibreChatModel(model) &&
    !isLocallyMintedDirectModel(model) &&
    !isHermesModel(model) &&
    (chat.userId == null || chat.userId == userId);

/// The chat and account a model picker opened for, captured as it opens and
/// handed to [applyChatModelPick] with the pick.
ChatSendOwner captureChatModelPickTarget(dynamic ref) =>
    captureChatSendOwner(ref);

/// Makes [model], picked in a picker that opened for [target], the open
/// chat's model and saves it (see [saveChatModelChoice]). Returns whether it
/// was applied.
///
/// A picker can stay open while another chat opens under it, say from a
/// notification, or while the account changes. Its pick is for the chat it
/// opened for, so it is then dropped: it neither changes the chat now open
/// nor is saved on it.
bool applyChatModelPick(
  dynamic ref,
  Model model, {
  required ChatSendOwner target,
}) {
  if (!chatSendOwnerIsCurrent(ref, target) ||
      !chatAcceptsModel(target.chat.conversation, model)) {
    return false;
  }
  // All picker entry points make a manual choice. A late catalog refresh
  // must not replace it with the account default.
  ref.read(isManualModelSelectionProvider.notifier).set(true);
  ref.read(selectedModelProvider.notifier).set(model);
  unawaited(saveChatModelChoice(ref, model));
  return true;
}

/// Saves [model], which the user just picked (from the model picker or with
/// an @-mention), as the open chat's model.
///
/// Open WebUI 0.12.5's web client saves the chat's model list as soon as the
/// model is changed, so the chat reopens on it even when nothing was sent
/// since. Conduit does the same, through [chatModelSaveQueueProvider]: the
/// list is stored with the local chat and sent as the chat's only changed
/// key, which every supported server merges without touching the chat's
/// date. Only a saved Open WebUI chat this account owns is changed, and only
/// to a model of that server; a new or temporary chat, someone else's chat,
/// and a Direct or Hermes model are left alone.
///
/// [ref] is a `Ref` or `WidgetRef`, read only before the first await.
/// Failures are logged and otherwise ignored: the pick still applies to what
/// is sent next.
Future<void> saveChatModelChoice(dynamic ref, Model model) async {
  final conversation = ref.read(activeConversationProvider) as Conversation?;
  if (conversation == null ||
      !chatModelPickPersists(
        conversation,
        model,
        ref.read(currentUserProvider2)?.id as String?,
      )) {
    return;
  }
  final String chatId = conversation.id;
  final models = <String>[model.id];

  // Regenerating an answer of a turn sent before now uses this model.
  final List<ChatMessage> messages = ref.read(chatMessagesProvider);
  ref
      .read(chatModelPickProvider.notifier)
      .record(
        chatId: chatId,
        modelId: model.id,
        promptIds: <String>{
          for (final message in messages)
            if (message.role == 'user') message.id,
        },
      );

  // The queue outlives [ref], which may belong to a sheet closing now.
  return ref.read(chatModelSaveQueueProvider.notifier).save(chatId, models);
}

/// Saves chats' model lists, one save at a time.
///
/// Only the newest list asked for each chat is saved, so an earlier pick can
/// never land after a later one. The list is stored with the local chat at
/// once. It is sent to the server once no reply is streaming in the chat: a
/// server before 0.12 merges the change by rewriting the whole chat without
/// a lock, which could overwrite the reply. After the server takes it, the
/// list is stored again, since a pull read before the pick may have put the
/// old one back, and the server's copy keeps its date, so no later pull
/// would correct it. It is sent under the chat's lock, as a push of the
/// whole chat is, so a push begun with the old list cannot land after it. A list belongs to the account that picked it: once
/// another account is signed in, or the same one again, it is neither sent
/// nor stored.
final chatModelSaveQueueProvider = NotifierProvider<ChatModelSaveQueue, void>(
  ChatModelSaveQueue.new,
);

/// A model list waiting to be saved: by the account that picked it, sent
/// with that account's credentials; after a failed send, again once
/// [retryAt] has come, [tries] sends made.
typedef _PendingModels = ({
  List<String> models,
  Object account,
  ApiAuthSnapshot? auth,
  int tries,
  DateTime? retryAt,
});

class ChatModelSaveQueue extends Notifier<void> {
  /// How long a model list waits after each failed send before the next; it
  /// is sent at most once more than there are waits.
  @visibleForTesting
  static List<Duration> modelSaveRetryWaits = const <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 4),
  ];

  /// How long a list waits on a chat that is only listed as running a task,
  /// with no reply streaming on screen, before the server is asked whether
  /// the task still runs.
  @visibleForTesting
  static Duration listedTaskCheckAfter = const Duration(seconds: 30);

  final Map<String, _PendingModels> _pending = <String, _PendingModels>{};

  /// Since when each chat has been waited on only for its task listing.
  final Map<String, DateTime> _listedSince = <String, DateTime>{};

  /// Chats the server ran no task of this account's in, by the listing's
  /// activation token when it said so: while that listing stands, the chat
  /// does not hold its list back.
  final Map<String, int?> _noTaskOfOurs = <String, int?>{};
  Future<void>? _running;

  @override
  void build() {}

  /// The account signed in now. Read, not watched: this queue is only ever
  /// read, so it would not rebuild while a save is under way.
  Object _account() => (
    ref.read(currentUserProvider2)?.id,
    ref.read(openWebUiAuthSessionEpochProvider),
  );

  /// Saves [models] as chat [chatId]'s list; completes once the queue has
  /// nothing left to send.
  Future<void> save(String chatId, List<String> models) {
    final account = _account();
    _pending[chatId] = (
      models: models,
      account: account,
      auth: ref.read(apiServiceProvider)?.captureAuthSnapshot(),
      tries: 0,
      retryAt: null,
    );
    unawaited(_store(chatId, models, account));
    return _running ??= _drain().whenComplete(() => _running = null);
  }

  /// Stores [models] as chat [chatId]'s list, unless an account other than
  /// [account] signed in while the chat was held.
  Future<void> _store(
    String chatId,
    List<String> models,
    Object account, {
    bool confirmed = false,
  }) async {
    final db = ref.read(appDatabaseProvider);
    if (db == null) return;
    try {
      await ref.read(chatLocksProvider).runExclusive(chatId, () async {
        if (!ref.mounted || _account() != account) return;
        await db.chatsDao.setChatModels(chatId, models, confirmed: confirmed);
      });
    } catch (error) {
      _logFailure(chatId, error);
    }
  }

  Future<void> _drain() async {
    while (_pending.isNotEmpty) {
      // A list another account picked is dropped.
      final account = _account();
      _pending.removeWhere((_, pending) => pending.account != account);
      // A chat whose reply still runs waits, as does a list waiting to be
      // sent again; the others' lists go first.
      final now = DateTime.now();
      final chatId = _pending.entries
          .where(
            (entry) =>
                !_streamingIn(entry.key) &&
                !(entry.value.retryAt?.isAfter(now) ?? false),
          )
          .map((entry) => entry.key)
          .firstOrNull;
      if (chatId == null) {
        if (_pending.isEmpty) return;
        // Not waited for: a slow answer must not hold up another chat's list.
        _confirmListedTasks();
        // The state is read again every moment: this queue is only ever
        // read, and Riverpod pauses the listeners of a provider nothing
        // listens to.
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (!ref.mounted) return;
        continue; // A newer list may have come in meanwhile.
      }
      final queued = _pending.remove(chatId)!;
      final (:models, account: _, :auth, :tries, retryAt: _) = queued;
      final api = ref.read(apiServiceProvider);
      if (api == null) continue;
      var sent = false;
      var replyStarted = false;
      try {
        await ref.read(chatLocksProvider).runExclusive(chatId, () async {
          // Another account may have signed in while the chat was held.
          if (!ref.mounted || _account() != account) return;
          // A reply may have started meanwhile, which the update must not
          // overwrite: the list waits for it again.
          if (_streamingIn(chatId)) {
            replyStarted = true;
            return;
          }
          await api.updateConversation(
            chatId,
            models: models,
            authSnapshot: auth,
          );
          sent = true;
        });
      } catch (error) {
        _logFailure(chatId, error);
        // A pull may put the old list back before a later push of the chat
        // sends this one: it is sent again after a wait, a few times, unless
        // a newer list for the chat came in meanwhile.
        if (tries < modelSaveRetryWaits.length) {
          _pending.putIfAbsent(
            chatId,
            () => (
              models: models,
              account: account,
              auth: auth,
              tries: tries + 1,
              retryAt: DateTime.now().add(modelSaveRetryWaits[tries]),
            ),
          );
        } else if (!_pending.containsKey(chatId)) {
          // Given up: the pick no longer holds over the server's list, so
          // a change made elsewhere shows again.
          ref
              .read(appDatabaseProvider)
              ?.chatsDao
              .releaseUnconfirmedModelList(chatId);
          // A pull while the pick held may have kept it over a list chosen
          // elsewhere, and pulls skip a chat the server has not changed
          // since: the server's copy is read again now.
          _refetchChat(chatId, account);
        }
        continue;
      }
      if (replyStarted) {
        _pending.putIfAbsent(chatId, () => queued);
        continue;
      }
      // A newer list for the chat is stored and sent in its own turn.
      if (sent &&
          ref.mounted &&
          account == _account() &&
          !_pending.containsKey(chatId)) {
        // The server has the list now; copies it sends from here on hold it.
        await _store(chatId, models, account, confirmed: true);
      }
    }
  }

  /// Asks the server about each waiting chat that has long been listed as
  /// running a task with no reply streaming on screen: a listing that an
  /// event missed while offline left behind would hold its list back for
  /// good. The server lists only this account's tasks, while a shared chat
  /// is listed for another person's too, so the listing itself stays; the
  /// list is sent once the server runs none of this account's there, which
  /// is safe: servers before 0.12, whose update rewrites the chat, have no
  /// shared replies, and later ones merge the change.
  void _confirmListedTasks() {
    final now = DateTime.now();
    final listed = ref.read(activeChatIdsProvider);
    for (final chatId in _pending.keys.toList()) {
      final onScreen =
          ref.read(activeConversationProvider)?.id == chatId &&
          ref.read(isChatStreamingProvider);
      if (onScreen || !listed.contains(chatId)) {
        _listedSince.remove(chatId);
        continue;
      }
      if (_askingTasksOf.contains(chatId)) continue;
      final since = _listedSince.putIfAbsent(chatId, () => now);
      if (now.difference(since) < listedTaskCheckAfter) continue;
      _listedSince[chatId] = now;
      final api = ref.read(apiServiceProvider);
      if (api == null) continue;
      final token = ref
          .read(activeChatIdsProvider.notifier)
          .activationToken(chatId);
      // Each chat is asked on its own: a slow answer holds up neither
      // another chat's ask nor the queue.
      _askingTasksOf.add(chatId);
      unawaited(
        _confirmNoTaskOfOurs(chatId, api.getTaskIdsByChat(chatId), token),
      );
    }
  }

  /// Chats whose tasks are being asked for: one ask at a time each.
  final Set<String> _askingTasksOf = <String>{};

  Future<void> _confirmNoTaskOfOurs(
    String chatId,
    Future<List<String>> taskIds,
    int? token,
  ) async {
    try {
      final tasks = await taskIds;
      if (!ref.mounted) return;
      if (tasks.isEmpty) _noTaskOfOurs[chatId] = token;
    } catch (_) {
      // Asked again after another wait.
    } finally {
      _askingTasksOf.remove(chatId);
    }
  }

  /// Whether a reply runs in chat [chatId]: one streaming on screen, or a
  /// task the server runs for it while another chat is open.
  bool _streamingIn(String chatId) {
    if (ref.read(activeConversationProvider)?.id == chatId &&
        ref.read(isChatStreamingProvider)) {
      return true;
    }
    if (!ref.read(activeChatIdsProvider).contains(chatId)) return false;
    // Listed again since the server ran none of ours: it holds again.
    final token = ref
        .read(activeChatIdsProvider.notifier)
        .activationToken(chatId);
    return !(_noTaskOfOurs.containsKey(chatId) &&
        _noTaskOfOurs[chatId] == token);
  }

  /// Reads chat [chatId] from the server, for [account]. A read that fails,
  /// or reads nothing, is tried again after the waits a save is, until one succeeds, a newer
  /// list for the chat comes in, or another account signs in; after the last
  /// wait the chat is left to the next change the server lists.
  void _refetchChat(String chatId, Object? account, {int tries = 0}) {
    void retryLater(Object error) {
      _logFailure(chatId, error);
      if (tries >= modelSaveRetryWaits.length) return;
      unawaited(
        Future<void>.delayed(modelSaveRetryWaits[tries], () {
          if (!ref.mounted ||
              _account() != account ||
              _pending.containsKey(chatId)) {
            return;
          }
          _refetchChat(chatId, account, tries: tries + 1);
        }),
      );
    }

    final Future<Object?> read;
    try {
      read = ref.read(syncEngineProvider.notifier).pullChatNow(chatId);
    } catch (error) {
      retryLater(error);
      return;
    }
    unawaited(
      read.then<void>((Object? conversation) {
        // Nothing read: the engine was not ready, or a bulk change outdated
        // the read.
        if (conversation == null) retryLater(StateError('chat not read'));
      }, onError: retryLater),
    );
  }

  void _logFailure(String chatId, Object error) {
    DebugLogger.warning(
      'chat-model-choice-not-saved',
      scope: 'chat/model',
      data: {'chatId': chatId, 'error': error.runtimeType.toString()},
    );
  }
}
