import 'dart:async';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show accountStoreForRead, kAccountRightsWait;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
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

/// A new chat's one draft, [to], and where drafts for Hermes models were kept
/// [apart], all of the account in use at [epoch].
typedef _NewChat = ({
  Object epoch,
  ComposerDraftContext to,
  List<ComposerDraftStore> apart,
});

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

  /// The new chats whose words could not be moved: the place that has them,
  /// where they are read and saved until they are.
  final _notMoved = <(ComposerDraftStore?, String), ComposerDraftContext>{};

  Future<Draft> get(DraftRef ref) async {
    final ComposerDraftContext context;
    if (_windowsPickModels && ref.chatId == null) {
      final chat = await _newChat(ref.folderId);
      context = await _bring(chat) ?? chat.to;
    } else {
      context = await _context(ref.chatId, ref.folderId);
    }
    final store = context.store;
    if (store == null) return const Draft(stored: false);
    return Draft(text: await store.read(context.scope, context.chatId) ?? '');
  }

  Future<Draft> save(DraftSave request) async {
    var context = await _context(request.chatId, request.folderId);
    context = _notMoved[(context.store, context.scope)] ?? context;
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
    if (!_windowsPickModels || chatId != null) {
      return _context(chatId, folderId);
    }
    final chat = await _newChat(folderId);
    await _bring(chat);
    return chat.to;
  }

  /// Brings what was kept apart for Hermes models into [chat]'s one draft. The
  /// place that has its words where that fails and the draft has none.
  Future<ComposerDraftContext?> _bring(_NewChat chat) async {
    final (:epoch, :to, :apart) = chat;
    final store = to.store;
    if (store == null) return null;
    final where = hermesNewChatScopesOf(to);
    // What is saved meanwhile goes where they are going.
    _notMoved.remove((store, to.scope));
    final left = <ComposerDraftStore>[];
    for (final from in apart) {
      try {
        await store.bring(
          from,
          where: where,
          to: to.scope,
          atWrite: () => _checkAccount(epoch),
        );
      } on Object catch (error) {
        _checkAccount(epoch);
        left.add(from);
        DebugLogger.warning(
          'hermes-drafts-not-moved',
          scope: 'daemon/drafts',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
    for (final from in left) {
      final scope = await store.scopeToBring(from, where: where, to: to.scope);
      _checkAccount(epoch);
      if (scope == null) continue;
      return _notMoved[(store, to.scope)] = (
        owner: to.owner,
        scope: scope,
        chatId: '',
        store: from,
        temporary: false,
      );
    }
    return null;
  }

  /// How long a read waits for the account: nobody can type in its box
  /// meanwhile. As long as a new chat waits for the account's rights.
  static const Duration _settling = kAccountRightsWait;

  /// With [settled], once the account in use is known and its storage open.
  /// Before that a draft would be taken for empty, and written over: where it
  /// takes longer than [_settling], this fails.
  Future<_NewChat> _newChat(String? folderId, {bool settled = true}) async {
    final late = Completer<void>();
    late.future.ignore();
    final limit = Timer(
      _settling,
      () => late.completeError(TimeoutException('the account is not settled')),
    );
    Future<void> inTime(Future<void> wait) => Future.any([wait, late.future]);
    try {
      if (settled) await _signInSettled(inTime);
      final epoch = _container.read(openWebUiAuthSessionEpochProvider);
      if (settled) {
        await inTime(accountStoreForRead(_container) ?? Future<void>.value());
      } else {
        await _serverKnown();
      }
      _checkAccount(epoch);
      final to = newChatDraftOfAnyModel(_container.read, folderId: folderId);
      if (settled &&
          to.store == null &&
          _container.read(openWebUiAccountAvailableProvider) &&
          _container.read(openWebUiDatabaseAccessProvider) !=
              OpenWebUiDatabaseAccessPhase.closed) {
        throw TimeoutException("the account's storage is not open yet");
      }
      return (
        epoch: epoch,
        to: to,
        apart: hermesNewChatDraftStores(_container.read),
      );
    } on TimeoutException {
      throw const RpcError(
        code: ConduitErrorCodes.timeout,
        debugMessage: "the account's drafts cannot be read yet",
      );
    } finally {
      limit.cancel();
    }
  }

  Future<void> _serverKnown() async {
    try {
      await readSettled(_container, activeServerProvider.future);
    } on Object {
      // None can be read: as without one.
    }
  }

  Future<void> _signInSettled(
    Future<void> Function(Future<void> wait) inTime,
  ) async {
    await inTime(_serverKnown());
    if (_container.read(activeServerProvider).value == null ||
        _container.read(primaryAccountKindProvider) ==
            PrimaryAccountKind.libreChat) {
      return;
    }
    final settled = Completer<void>();
    final watch = _container.listen(authNavigationStateProvider, (_, state) {
      if (state != AuthNavigationState.loading && !settled.isCompleted) {
        settled.complete();
      }
    }, fireImmediately: true);
    try {
      await inTime(settled.future);
    } finally {
      watch.close();
    }
  }

  /// Throws once another account is in use than at [epoch].
  void _checkAccount(Object epoch) {
    if (identical(epoch, _container.read(openWebUiAuthSessionEpochProvider))) {
      return;
    }
    throw const RpcError(
      code: ConduitErrorCodes.sessionExpired,
      debugMessage: 'the account changed',
    );
  }

  Future<ComposerDraftContext> _context(
    String? chatId,
    String? folderId,
  ) async {
    if (_windowsPickModels && chatId == null) {
      // Not waiting for another account: these words are not its own.
      return (await _newChat(folderId, settled: false)).to;
    }
    // Placed for the account in use when asked: once another one is, the
    // chat id may name one of its chats, whose draft is not this one's.
    final account = _container.read(openWebUiAuthSessionEpochProvider);
    final active = chatId == null ? null : await _conversation(chatId);
    _checkAccount(account);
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
