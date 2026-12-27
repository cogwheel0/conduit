import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_service.dart';
import 'settled.dart';
import 'stored_chat.dart';
import 'temporary_chats.dart';

/// Implements `drafts.*`: the composer's text, kept per chat in the
/// account's database as mobile keeps it.
///
/// Where a draft lives is the core's [resolveComposerDraftContext]: a stored
/// chat's under its id, a new chat's under its folder, a Hermes session's
/// under its connection, in the database its messages use. A temporary or
/// read-only chat keeps none.
final class DraftsService {
  DraftsService(
    this._container, {
    required TemporaryChats temporary,
    bool windowsPickModels = false,
  }) : _temporary = temporary,
       _windowsPickModels = windowsPickModels;

  final ProviderContainer _container;
  final TemporaryChats _temporary;

  /// Whether each window shows a model of its own. The app's selected one is
  /// then no window's, and a new chat has one draft, whatever model it is for;
  /// else that is where the app's own composer keeps it.
  final bool _windowsPickModels;

  Future<Draft> get(DraftRef ref) async {
    final context = await contextFor(ref.chatId, ref.folderId);
    final store = context.store;
    if (store == null) return const Draft(stored: false);
    return Draft(text: await store.read(context.scope, context.chatId) ?? '');
  }

  Future<Draft> save(DraftSave request) async {
    final context = await _context(request.chatId, request.folderId);
    final store = context.store;
    if (store == null) return Draft(text: request.text, stored: false);
    try {
      await store.save(context.scope, context.chatId, request.text);
    } on StateError catch (error) {
      DebugLogger.warning(
        'draft-not-kept',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      // The chat was deleted, here or elsewhere: nothing to keep it under.
      return Draft(text: request.text, stored: false);
    }
    return Draft(text: request.text);
  }

  /// Where [chatId]'s draft (a new chat's in [folderId]) lives, for what
  /// else is kept with it: its recordings (`recordings.*`).
  Future<ComposerDraftContext> contextFor(
    String? chatId,
    String? folderId,
  ) async {
    final context = await _context(chatId, folderId);
    if (_windowsPickModels && chatId == null) {
      try {
        await bringHermesNewChatDrafts(_container.read, context);
      } on Object catch (error) {
        // They stay where they are, and are looked for again next time.
        DebugLogger.warning(
          'hermes-drafts-not-moved',
          scope: 'daemon/drafts',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
    return context;
  }

  Future<ComposerDraftContext> _context(
    String? chatId,
    String? folderId,
  ) async {
    // Placed for the account in use when asked: once another one is, the
    // chat id may name one of its chats, whose draft is not this one's.
    final account = _container.read(openWebUiAuthSessionEpochProvider);
    final active = chatId == null ? null : await _conversation(chatId);
    if (_windowsPickModels && chatId == null) {
      // Whether there is an account says where the draft is. Answered before
      // that, a window would take it for empty and write over it.
      try {
        await readSettled(_container, activeServerProvider.future);
      } on Object {
        // None can be read: as without one.
      }
    }
    if (!identical(account, _container.read(openWebUiAuthSessionEpochProvider))) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed',
      );
    }
    if (_windowsPickModels && chatId == null) {
      return newChatDraftOfAnyModel(_container.read, folderId: folderId);
    }
    return resolveComposerDraftContext(
      _container.read,
      active: active,
      selected: _container.read(selectedModelProvider),
      pendingFolderId: chatId == null ? folderId : null,
      temporaryEnabled: false,
    );
  }

  /// Enough of [chatId]'s conversation to place its draft: whose it is, and
  /// where its messages are kept. A Hermes session's transcript is not
  /// fetched for that, nor a temporary chat's (which keeps no draft).
  Future<Conversation> _conversation(String chatId) async {
    final now = DateTime.now();
    final bare = Conversation(
      id: chatId,
      title: '',
      createdAt: now,
      updatedAt: now,
    );
    if (hermesSessionOf(chatId) case final sessionId?) {
      return markNativeHermesConversation(
        bare.copyWith(
          metadata: <String, dynamic>{
            'backend': 'hermes',
            'hermesSessionId': sessionId,
          },
        ),
      );
    }
    if (_temporary.contains(chatId)) return bare;
    // Never read from the server, which does not know such an id.
    if (TemporaryChats.isTemporary(chatId)) {
      return await _keptHere(chatId)
          ? withChatStorageProvenance(bare, ChatStorageKind.openWebUi)
          : bare;
    }
    try {
      return await readStoredChat(_container, chatId);
    } on Object {
      // Not readable now: its draft stays where its messages are kept.
      return chatId.startsWith('direct-local:')
          ? withChatStorageProvenance(bare, ChatStorageKind.directLocal)
          : bare;
    }
  }

  /// Whether the account's database holds the chat first made as [chatId],
  /// under the id its server gave it since too. It holds no temporary chat.
  Future<bool> _keptHere(String chatId) async {
    final database = _container.read(appDatabaseProvider);
    if (database == null) return false;
    try {
      // In one transaction, as the chat takes its server's id in one: between
      // the two reads it would be found under neither.
      return await database.transaction(() async {
        final id = await database.composerDraftsDao.resolveChatId(
          'chat',
          chatId,
        );
        return await database.chatsDao.getChat(id) != null;
      });
    } on Object {
      // Closed under this read, as an account change does.
      return false;
    }
  }
}
