import 'package:conduit_core/database/database_manager.dart'
    show DatabaseOpenDeferred, DatabaseOpenReady;
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show FileUploadState;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseManagerProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show waitingMessagesOf;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart' show ComposerMentionDto;
import 'package:riverpod/riverpod.dart';

import 'direct_files_service.dart';
import 'draft_items_service.dart';
import 'draft_mentions.dart';

/// What waits behind the answers of the windows' chats as their account is
/// left: it goes into the chats' stored drafts, where it is again with the
/// account.
///
/// No window has seen those drafts: until the account is left, a window is told
/// of its own words alone, and what it saves is stored with the messages behind
/// it, also after that until the draft is read. The queues themselves go with
/// their chats. A chat that stays open after all has its queue as it was, and its
/// draft, too.
final class WaitingMessages {
  WaitingMessages(
    this._container, {
    required Iterable<ProviderContainer> Function() chats,
    required Future<ComposerDraftContext> Function(String chatId) draftOf,
    required Future<String> Function(String name, Stream<List<int>> bytes) copy,
  }) : _chats = chats,
       _draftOf = draftOf,
       _copy = copy;

  final ProviderContainer _container;

  /// The chats that a change of account closes.
  final Iterable<ProviderContainer> Function() _chats;
  final Future<ComposerDraftContext> Function(String chatId) _draftOf;

  /// Makes a draft's own copy of a file, and names it.
  final Future<String> Function(String name, Stream<List<int>> bytes) _copy;

  final _kept = <MessagesInDraft>[];

  /// By the chat whose queue was held for the account to be left: has it wait on
  /// as before.
  final _held = <(ProviderContainer, void Function())>[];
  Future<void> _turn = Future<void>.value();
  int _changes = 0;

  /// Whether some can go to a draft, and whether some, in a temporary chat,
  /// can't.
  ({bool kept, bool lost}) get now {
    final chats = [for (final chat in _chats()) waitingMessagesOf(chat)];
    return (
      kept: chats.any((chat) => chat.kept),
      lost: chats.any((chat) => chat.lost),
    );
  }

  /// Runs [change], which can leave the account ([keep]). Once no such change
  /// is on its way, the drafts of an account that stayed are as before.
  Future<T> during<T>(Future<T> Function() change) async {
    _changes++;
    try {
      return await change();
    } finally {
      if (--_changes == 0) await _inTurn(_over);
    }
  }

  /// Stores what waits now. When that fails, the account is not to be left, and
  /// what waits goes on waiting for its answer. So it does where the account stays
  /// for another reason, once that is known ([during]).
  Future<void> keep() async {
    final stay = <(ProviderContainer, void Function())>[];
    try {
      for (final chat in [..._chats()]) {
        if (!chat.read(chatDraftQueueProvider.exists)) continue;
        stay.add((
          chat,
          await chat
              .read(chatDraftQueueProvider.notifier)
              .keepAll((queue, files) => _keep(chat, queue, files)),
        ));
      }
    } on Object {
      for (final (_, back) in stay) {
        back();
      }
      rethrow;
    }
    _held.addAll(stay);
  }

  /// False: the queue stays as it is until its chat is closed.
  Future<bool> _keep(
    ProviderContainer chat,
    ChatDraftQueue queue,
    List<FileUploadState> files,
  ) async {
    final place = await _draftOf(queue.chatId);
    final store = place.store ?? _storeWithoutSession(queue);
    if (store == null) return false;
    final draft = (
      owner: place.owner,
      scope: place.scope,
      chatId: place.chatId,
      store: store,
      temporary: place.temporary,
    );
    final account = _container.read(primaryAccountProvider);
    // Held here for its message alone, a file goes with that.
    final copies = {
      for (final file in files)
        if (DirectFilesService.holds(file.fileId ?? ''))
          file.fileId: await _copied(file),
    };
    try {
      await inDraft(draft, (before) async {
        final (:scope, :chatId, store: _, owner: _, temporary: _) = draft;
        // Of a chat that is gone, they are the draft's.
        if (before != null && _isOpen(before)) await before._takeOut();
        final items = await store.readItems(scope, chatId);
        final there = {
          for (final item in items)
            if (StoredComposerItem.decode(item) case StoredComposerContext(
              :final attachment,
            ))
              attachment.id,
        };
        final text = await store.read(scope, chatId) ?? '';
        final now = MessagesInDraft._(
          chat: chat,
          store: store,
          scope: scope,
          chatId: chatId,
          account: account,
          text: text,
          mentions: DraftMentions.of(items, text),
          items: DraftMentions.without(items),
          texts: [for (final message in queue.drafts) message.text],
          beside: [
            for (final file in files)
              StoredComposerFile(
                name: file.fileName,
                size: file.fileSize,
                kept: copies[file.fileId],
                fileId: copies.containsKey(file.fileId) ? null : file.fileId,
                // Its name at least, to attach it again.
                failed:
                    copies.containsKey(file.fileId) &&
                    copies[file.fileId] == null,
                isImage: file.isImage,
                destination: copies.containsKey(file.fileId)
                    ? AttachmentDestination.device
                    : queue.kind == ChatDraftQueueChat.libreChat
                    ? AttachmentDestination.libreChat
                    : AttachmentDestination.openWebUi,
                account: account.id,
              ).encode(),
            for (final message in queue.drafts)
              for (final item in message.contextAttachments)
                if (there.add(item.id)) StoredComposerContext(item).encode(),
          ],
        );
        await now._putIn();
        _kept
          ..remove(before)
          ..add(now);
      });
    } on StateError {
      // Its chat was deleted: there is no draft for it.
    }
    return false;
  }

  /// The drafts of the LibreChat account that is left, [queue]'s, once its session
  /// ended: its storage is still there, and its own, as its id is of one person.
  ComposerDraftStore? _storeWithoutSession(ChatDraftQueue queue) {
    final account = queue.account;
    if (queue.kind != ChatDraftQueueChat.libreChat || account is! String) {
      return null;
    }
    final manager = _container.read(libreChatDatabaseManagerProvider);
    return switch (manager.openForServerIdIfReady(account)) {
      DatabaseOpenReady(:final database) => DraftItemsService.draftsIn(
        _container,
        database,
      ),
      DatabaseOpenDeferred() => null,
    };
  }

  Future<String?> _copied(FileUploadState file) async {
    try {
      return await _copy(file.fileName, file.file.openRead());
    } on Exception catch (error) {
      DebugLogger.warning(
        'waiting-file-not-copied',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  /// Whether the chat that [kept] waited in is open still, with its queue. An
  /// account that is left closes it, whichever is in charge by now.
  bool _isOpen(MessagesInDraft kept) =>
      kept._chat != null && _hasOpen(kept._chat!);

  bool _hasOpen(ProviderContainer chat) =>
      _chats().any((open) => identical(open, chat));

  /// Account [id] is signed out of, and its drafts are deleted.
  void forget(String id) => _kept.removeWhere((kept) => kept._account.id == id);

  /// Runs [work], which reads or writes [draft], with the messages it holds
  /// that no window knows of. No other work on a draft runs meanwhile. One that
  /// [tells] a window what the draft holds has it know them, too, once their chat
  /// is gone.
  Future<T> inDraft<T>(
    ComposerDraftContext draft,
    Future<T> Function(MessagesInDraft? kept) work, {
    bool tells = false,
  }) => _inTurn(() {
    final store = draft.store;
    final account = _container.read(primaryAccountProvider);
    final kept = _kept
        .where(
          (kept) =>
              kept._account == account &&
              kept._scope == draft.scope &&
              kept._chatId == draft.chatId,
        )
        .firstOrNull;
    if (kept == null || store == null) return work(null);
    // The account's storage is opened anew as it comes back.
    kept._store = store;
    if (!tells || _isOpen(kept)) return work(kept);
    _kept.remove(kept);
    return work(null);
  });

  /// [inDraft], for [work] that changes the stored draft itself: the messages
  /// are out of it meanwhile.
  Future<T> withoutThem<T>(
    ComposerDraftContext draft,
    Future<T> Function() work,
  ) => inDraft(draft, (kept) async {
    if (kept == null) return work();
    await kept._takeOut();
    try {
      return await work();
    } finally {
      final items = await kept._store.readItems(kept._scope, kept._chatId);
      final text = await kept._store.read(kept._scope, kept._chatId) ?? '';
      kept
        ..items = DraftMentions.without(items)
        ..text = text
        ..mentions = DraftMentions.of(items, text);
      await kept._putIn();
    }
  });

  Future<void> _over() async {
    final held = [..._held];
    _held.clear();
    final stuck = <ProviderContainer>{};
    for (final draft in [..._kept]) {
      if (!_isOpen(draft)) {
        draft._chat = null;
        continue;
      }
      _kept.remove(draft);
      try {
        await draft._takeOut();
      } on Object catch (error) {
        // They are in both places then: better twice than not at all. None is
        // sent by itself.
        stuck.add(draft._chat!);
        DebugLogger.warning(
          'waiting-messages-not-taken-back',
          scope: 'daemon/drafts',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
    for (final (chat, stay) in held) {
      if (_hasOpen(chat) && !stuck.contains(chat)) stay();
    }
  }

  Future<T> _inTurn<T>(Future<T> Function() work) {
    final done = _turn.then((_) => work());
    _turn = done.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return done;
  }
}

/// A stored draft with messages behind it, and what the windows know of it: its
/// [text], the [mentions] in that, and [items].
final class MessagesInDraft {
  MessagesInDraft._({
    required ProviderContainer chat,
    required ComposerDraftStore store,
    required String scope,
    required String chatId,
    required PrimaryAccountRef account,
    required this.text,
    required this.mentions,
    required this.items,
    required List<String> texts,
    required this.beside,
  }) : _chat = chat,
       _store = store,
       _scope = scope,
       _chatId = chatId,
       _account = account,
       _texts = texts;

  /// Null once it is known to be gone.
  ProviderContainer? _chat;
  ComposerDraftStore _store;
  final String _scope;
  final String _chatId;
  final PrimaryAccountRef _account;
  final List<String> _texts;

  String text;
  List<ComposerMentionDto> mentions;
  List<String> items;

  /// What the messages hold beside their words.
  final List<String> beside;

  /// [text] with the messages behind it.
  String behind(String text) => draftWithMessages(text, _texts, plain: true);

  /// What was picked in [text], which has [mentions], and in the messages behind it.
  List<ComposerMentionDto> mentionsBehind(
    String text,
    List<ComposerMentionDto> mentions,
  ) => [...mentions, ...DraftMentions.behind(text, _texts)];

  Future<void> _putIn() {
    final all = behind(text);
    return _put([
      ...items,
      ...beside,
      ?DraftMentions.encode(all, mentionsBehind(text, mentions)),
    ], (_) => all);
  }

  /// The stored draft is without the messages again. What came behind them
  /// since stays: a message that could not go out is put back into its draft.
  Future<void> _takeOut() async {
    final stored = DraftMentions.without(
      await _store.readItems(_scope, _chatId),
    );
    final from = items.length;
    var there = stored.length >= from + beside.length;
    for (final (at, item) in beside.indexed) {
      there = there && stored[from + at] == item;
    }
    if (there) stored.removeRange(from, from + beside.length);
    await _put([...stored, ?DraftMentions.encode(text, mentions)], (row) {
      final all = behind(text);
      if (!row.startsWith(all)) return row;
      final rest = '$text${row.substring(all.length)}';
      return text.isEmpty ? rest.trimLeft() : rest;
    });
  }

  Future<void> _put(List<String> items, String Function(String row) words) =>
      _store.whileOpen(
        () => _store.putWithWords(_scope, _chatId, items, words),
      );
}
