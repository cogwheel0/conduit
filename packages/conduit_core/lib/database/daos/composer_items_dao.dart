import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/composer_items.dart';

part 'composer_items_dao.g.dart';

@DriftAccessor(tables: [ComposerItems])
class ComposerItemsDao extends DatabaseAccessor<AppDatabase>
    with _$ComposerItemsDaoMixin, LastingWatches {
  ComposerItemsDao(super.db);

  Future<String> _resolve(String scope, String chatId) =>
      attachedDatabase.composerDraftsDao.resolveChatId(scope, chatId);

  Future<List<String>> _payloads(String scope, String chatId) =>
      (select(composerItems)
            ..where((r) => r.scope.equals(scope) & r.chatId.equals(chatId))
            ..orderBy([(r) => OrderingTerm.asc(r.position)]))
          .map((row) => row.payload)
          .get();

  Future<void> _put(String scope, String chatId, List<String> payloads) async {
    await discardChat(scope, chatId);
    await batch(
      (batch) => batch.insertAll(composerItems, [
        for (final (position, payload) in payloads.indexed)
          ComposerItemsCompanion.insert(
            scope: scope,
            chatId: chatId,
            position: position,
            payload: payload,
          ),
      ]),
    );
  }

  Future<List<String>> read(String scope, String chatId) =>
      attachedDatabase.transaction(
        () async => _payloads(scope, await _resolve(scope, chatId)),
      );

  /// Draft [scope]/[chatId] holds exactly [payloads] now. A deleted chat's
  /// holds none: then this is false. Throws, as its words do, where the chat
  /// isn't stored: what it held would stay for good, and its files with it.
  Future<bool> replace(String scope, String chatId, List<String> payloads) =>
      attachedDatabase.transaction(() async {
        final resolved = await _resolve(scope, chatId);
        final chat = scope == 'chat' && payloads.isNotEmpty
            ? await attachedDatabase.chatsDao.getChat(resolved)
            : null;
        if (scope == 'chat' && payloads.isNotEmpty && chat == null) {
          throw StateError('The chat is no longer stored');
        }
        final gone = await attachedDatabase.composerDraftsDao.chatGone(
          scope,
          resolved,
        );
        await _put(scope, resolved, gone ? const [] : payloads);
        return !gone || payloads.isEmpty;
      });

  Future<void> discardChat(String scope, String chatId) => (delete(
    composerItems,
  )..where((r) => r.scope.equals(scope) & r.chatId.equals(chatId))).go();

  /// What draft [scope]/[from] holds comes after what [to]'s does.
  Future<void> remap(String scope, String from, String to) =>
      move(scope, from, scope, to);

  Future<void> move(
    String scope,
    String chatId,
    String toScope,
    String toChatId,
  ) async {
    if (scope == toScope && chatId == toChatId) return;
    final moving = await _payloads(scope, chatId);
    if (moving.isEmpty) return;
    if (toScope != 'chat' &&
        await attachedDatabase.composerDraftsDao.chatGone(toScope, toChatId)) {
      throw StateError('The chat is no longer available for draft edits');
    }
    await _put(toScope, toChatId, [
      ...await _payloads(toScope, toChatId),
      ...moving,
    ]);
    await discardChat(scope, chatId);
  }

  Future<List<String>> everyPayload() =>
      select(composerItems).map((row) => row.payload).get();

  /// The scopes of the new chats that hold something.
  Future<List<String>> newChatScopes() =>
      (selectOnly(composerItems, distinct: true)
            ..addColumns([composerItems.scope])
            ..where(composerItems.chatId.equals('')))
          .map((row) => row.read(composerItems.scope)!)
          .get();
}
