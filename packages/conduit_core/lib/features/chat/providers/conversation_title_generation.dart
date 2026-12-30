// Generate Title for a saved Open WebUI chat, as the Generate button of Open
// WebUI 0.13's chat title does. The phone's chat menu and the desktop daemon
// call it; the rules live here, tested without Flutter.
import 'dart:async';

import 'package:conduit_core/database/daos/outbox_update_edits.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/services/chat_title_generation.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';

/// How [generateConversationTitle] ended, when it did not fail.
enum ConversationTitleOutcome {
  /// A new title was saved on the server.
  saved,

  /// The model wrote the title the chat already had.
  unchanged,

  /// The model wrote no title (or the chat has nothing to title).
  none,

  /// The chat was renamed while the model wrote one, and keeps that name.
  kept,
}

/// What [generateConversationTitle] did: the [outcome], the [title] the
/// model wrote (all but [ConversationTitleOutcome.none]), and whether the account that asked
/// is still the signed-in one ([current]), so the caller confirms it only
/// then.
typedef GeneratedConversationTitle = ({
  ConversationTitleOutcome outcome,
  String? title,
  bool current,
});

/// Asks the server for a title made from the Open WebUI chat
/// [conversationId] and saves it straight away.
///
/// Every request goes out as the account that asked, by its auth session, and
/// through the client in use then: a new route or new proxy cookies rebuild
/// the client within one. Once the session changed no more are sent, and an
/// unsaved title throws [OpenWebUiAccountChangedException]. The title is saved
/// only while the chat still has the title it had when asked: a rename made
/// while the model wrote one is kept.
///
/// The model asked is [selectedModelId], or, when that is null and
/// [conversationId] is the open chat, the model picked there, then the chat's
/// own (see [chatTitleRequest]); only the server's own models can title a
/// chat. Throws when the request cannot be made or fails.
Future<GeneratedConversationTitle> generateConversationTitle(
  dynamic ref,
  String conversationId, {
  String? selectedModelId,
}) async {
  var rawConversationId = ChatStorageIdentity.parse(conversationId).rawId;
  final Object session = ref.read(openWebUiAuthSessionEpochProvider);
  if (ref.read(apiServiceProvider) == null) {
    rawConversationId = await untilOpenWebUiClientBack(
      ref,
      session,
      rawConversationId,
    );
  }
  bool current() =>
      identical(session, ref.read(openWebUiAuthSessionEpochProvider));
  Future<T> send<T>(
    Future<T> Function(ApiService api, ApiAuthSnapshot authSnapshot) request,
  ) => sendAuthorizedInOpenWebUiSession(ref, session, request);

  // Read with the account, before any wait: the title is stored with the
  // chats of the account that asked, under that database's locks, never with
  // another's that holds a chat under the same id. Leased, as a rename is: an
  // account switch to another server keeps the database open for the title,
  // and one closing already is not asked to.
  final AppDatabase? database = ref.read(appDatabaseProvider);
  final ChatLocks titleLocks = ref.read(chatTitleLocksProvider);
  final ChatLocks chatLocks = ref.read(chatLocksProvider);
  final DatabaseManager databases = ref.read(databaseManagerProvider);
  final Conversations chats = ref.read(conversationsProvider.notifier);
  final SyncEngine sync = ref.read(syncEngineProvider.notifier);
  final chosenSince = database?.chatsDao.localTitleClock ?? 0;
  final lease = database == null
      ? null
      : databases.tryAcquireLease(database);
  if (database != null &&
      lease == null &&
      databases.serverIdForDatabase(database) != null) {
    throw const OpenWebUiAccountChangedException();
  }
  try {
    var modelId = selectedModelId;
    if (modelId == null) {
      final open = openChatAskedFor(
        ref,
        session,
        asked: conversationId,
        now: rawConversationId,
      );
      if (open != null) {
        modelId = (ref.read(selectedModelProvider) as Model?)?.id;
      }
    }
    // Only the server's own models can title a chat: not a Direct or Hermes
    // model, which turns of an Open WebUI chat may have used. The model list
    // leaves out models hidden from the picker, which are still the server's,
    // so only a model it lists as Direct or Hermes is passed over.
    final directModels = ref.read(directModelRegistryProvider);
    List<Model>? knownModels;
    try {
      final models = ref.read(modelsProvider.future) as Future<List<Model>>;
      knownModels = await models.timeout(const Duration(seconds: 5));
    } catch (_) {}
    bool isServerModel(String id) {
      for (final model in knownModels ?? const <Model>[]) {
        if (model.id != id) continue;
        return !isHermesModel(model) && directModels.resolve(model) == null;
      }
      return true;
    }

    final chatJson = await send(
      (api, authSnapshot) =>
          api.getChatRaw(rawConversationId, authSnapshot: authSnapshot),
    );
    // A chat the server does not hold has nothing to title there.
    if (chatJson == null) throw StateError('Chat not found');
    final titleAsked = chatJson['title'];
    final request = chatTitleRequest(
      chatJson,
      selectedModelId: modelId,
      isServerModel: isServerModel,
    );
    final title = request == null
        ? null
        : (await send(
            (api, authSnapshot) => api.generateChatTitle(
              model: request.model,
              messages: request.messages,
              authSnapshot: authSnapshot,
            ),
          ))?.trim();
    // Nor does the next account hear that there was nothing to save.
    if (!current()) throw const OpenWebUiAccountChangedException();
    if (title == null || title.isEmpty) {
      return (
        outcome: ConversationTitleOutcome.none,
        title: null,
        current: true,
      );
    }
    if (title == titleAsked) {
      // Asked for by the person, as a saved one is.
      await chatLocks.runInBackground(
        rawConversationId,
        () async => database?.outboxDao.nameCompletions(rawConversationId),
      );
      return (
        outcome: ConversationTitleOutcome.unchanged,
        title: title,
        current: true,
      );
    }
    // Told apart from the title the server stored, not the chat list's copy,
    // which can lag it or show an empty title as "Chat".
    var saved = false;
    await titleLocks.runExclusive(
      rawConversationId,
      // In the chat's own lock too: a full save of the chat sends the title it
      // read, so one under way finishes before this one is written, and one
      // after it reads the new title from the database.
      () => chatLocks.runInBackground(rawConversationId, () async {
        // Compared as the server stores it, as it was when the title was asked
        // for: a rename made meanwhile is kept.
        final stored = await send(
          (api, authSnapshot) =>
              api.getChatRaw(rawConversationId, authSnapshot: authSnapshot),
        );
        if (stored == null || stored['title'] != titleAsked) return;
        // One made here can still be on its way there.
        final waiting = await database?.outboxDao.pendingChatEdits(
          rawConversationId,
        );
        if (waiting?.title ?? false) return;
        if (database?.chatsDao.titleWrittenSince(
              rawConversationId,
              chosenSince,
            ) ??
            false) {
          return;
        }
        await send(
          (api, authSnapshot) => api.updateConversation(
            rawConversationId,
            title: title,
            authSnapshot: authSnapshot,
          ),
        );
        // Stored as a server-made title, so a later save of the chat does
        // not send the old one back, and shown as stored, in the same turn
        // of the chat's lock: what writes the chat next, a rename that
        // waited for it or a pull of another device's title, shows its own.
        final storedTitle = await database?.chatsDao.updateServerGeneratedTitle(
          rawConversationId,
          title,
          chosenSince: chosenSince,
        );
        saved = storedTitle == null || storedTitle == title;
        if (saved) {
          database?.chatsDao.noteTitleWritten(rawConversationId, title);
        } else {
          // One the person chose meanwhile, which the server just lost.
          await database!.outboxDao.sendTitleAgain(rawConversationId);
          sync.drainNowForDatabase(database).ignore();
        }
        // Asked for by the person: a waiting request makes up no other.
        await database?.outboxDao.nameCompletions(rawConversationId);
        if (current()) {
          chats.showTitle(rawConversationId, storedTitle ?? title);
        }
      }),
    );
    return (
      outcome: saved
          ? ConversationTitleOutcome.saved
          : ConversationTitleOutcome.kept,
      title: title,
      current: current(),
    );
  } finally {
    await lease?.release();
  }
}
