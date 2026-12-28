import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/composer_drafts.dart';

part 'composer_drafts_dao.g.dart';

@DriftAccessor(tables: [ComposerDrafts])
class ComposerDraftsDao extends DatabaseAccessor<AppDatabase>
    with _$ComposerDraftsDaoMixin {
  ComposerDraftsDao(super.db);

  /// The scope of words the sync gave back to a chat's draft (the question
  /// of a queued turn the server's copy of the chat could not keep), kept
  /// apart from the `chat` row a composer reads and writes. Nothing shows
  /// them yet: they wait in storage, following their chat.
  static const String recoveredChatScope = 'chatRecovered';

  /// Keeps [words] for chat [chatId]'s draft, below any kept before; a chat
  /// gone or deleted takes none ([StateError]).
  Future<void> appendRecovered(String chatId, String words) =>
      attachedDatabase.transaction(() async {
        final resolved = await resolveChatId('chat', chatId);
        final chat = await attachedDatabase.chatsDao.getChat(resolved);
        if (chat == null || chat.deleted) {
          throw StateError('The chat is no longer available for draft edits');
        }
        final kept = await _readExact(recoveredChatScope, resolved);
        await into(composerDrafts).insertOnConflictUpdate(
          ComposerDraftsCompanion.insert(
            scope: recoveredChatScope,
            chatId: resolved,
            // Trimmed once, as kept; what waits is never trimmed again.
            content: _below(kept?.content, words.trimRight()),
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      });

  /// The words given back to chat [chatId]'s draft that wait, if any.
  Future<String?> readRecovered(String chatId) =>
      attachedDatabase.transaction(() async {
        final resolved = await resolveChatId('chat', chatId);
        return (await _readExact(recoveredChatScope, resolved))?.content;
      });

  /// Waiting words [above] with [words] kept after them, [above] as it is.
  static String _below(String? above, String words) =>
      above == null || above.isEmpty ? words : '$above\n\n$words';

  Future<void> _deleteExact(String scope, String chatId) => (delete(
    composerDrafts,
  )..where((row) => row.scope.equals(scope) & row.chatId.equals(chatId))).go();

  Future<ComposerDraft?> readDraft(String scope, String chatId) =>
      attachedDatabase.transaction(() async {
        final resolved = await resolveChatId(scope, chatId);
        return _readExact(scope, resolved);
      });

  Future<String> resolveChatId(String scope, String chatId) async {
    if (scope != 'chat') return chatId;
    var current = chatId;
    final seen = <String>{};
    while (seen.add(current)) {
      final next = await attachedDatabase.syncMetaDao.getChatRemapTarget(
        current,
      );
      if (next == null) return current;
      current = next;
    }
    throw StateError('Invalid chat draft ownership');
  }

  /// The new chats' scopes [taken] takes that hold a draft or a recording, and
  /// those drafts, the newest first. Not those of a Hermes connection that is
  /// gone, whatever became of deleting them.
  Future<({Set<String> scopes, List<ComposerDraft> drafts})> newChatsWhere(
    bool Function(String scope) taken,
  ) => attachedDatabase.transaction(() async {
    bool where(String scope) =>
        taken(scope) && !_goneHermes.contains(hermesIdentityOf(scope));
    final drafts =
        await (select(composerDrafts)
              ..where((row) => row.chatId.equals(''))
              ..orderBy([(row) => OrderingTerm.desc(row.updatedAt)]))
            .get();
    drafts.removeWhere((row) => !where(row.scope));
    return (
      scopes: {
        for (final row in drafts) row.scope,
        ...(await attachedDatabase.composerRecordingsDao.newChatScopes()).where(
          where,
        ),
        ...(await attachedDatabase.composerItemsDao.newChatScopes()).where(
          where,
        ),
      },
      drafts: drafts,
    );
  });

  Future<ComposerDraft?> _readExact(String scope, String chatId) =>
      (select(composerDrafts)..where(
            (row) => row.scope.equals(scope) & row.chatId.equals(chatId),
          ))
          .getSingleOrNull();

  Future<void> saveDraft({
    required String scope,
    required String chatId,
    required String content,
    required int updatedAt,
  }) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    if (content.isNotEmpty && await chatGone(scope, resolved)) {
      throw StateError('The chat is no longer available for draft edits');
    }
    if (content.isEmpty) {
      await (delete(composerDrafts)..where(
            (row) => row.scope.equals(scope) & row.chatId.equals(resolved),
          ))
          .go();
      return;
    }
    await into(composerDrafts).insertOnConflictUpdate(
      ComposerDraftsCompanion.insert(
        scope: scope,
        chatId: resolved,
        content: content,
        updatedAt: updatedAt,
      ),
    );
  });

  /// Whether nothing could show what draft [scope]/[chatId] holds any more: its
  /// chat was deleted, or never stored, or its Hermes connection forgotten.
  Future<bool> chatGone(String scope, String chatId) async {
    if (scope != 'chat') {
      return _goneHermesChats.contains((scope, chatId)) ||
          _goneHermes.contains(hermesIdentityOf(scope));
    }
    final chat = await attachedDatabase.chatsDao.getChat(chatId);
    return chat == null || chat.deleted;
  }

  /// The Hermes chats and connections deleted since the app started. Their chats
  /// have no row here to ask, and a write begun before then can still come. A
  /// chat's id can be back ([hermesChatIsBack]); an identity never is, as each
  /// change of a connection makes another.
  final _goneHermesChats = <(String scope, String chatId)>{};
  final _goneHermes = <String>{};

  /// How often each Hermes chat was deleted.
  final _hermesDeletes = <(String scope, String chatId), int>{};

  /// The identity of the Hermes connection [scope]'s chats are of, new ones
  /// too (`resolveComposerDraftContext`'s scopes); null for any other scope.
  static String? hermesIdentityOf(String scope) => switch (scope.split(':')) {
    // A folder's id can have colons of its own.
    ['hermes', final identity] || ['new', 'hermes', final identity, _, ...] =>
      identity,
    _ => null,
  };

  Future<void> deleteChatDraft(String chatId) => deleteDraft('chat', chatId);

  /// Deletes what Hermes chat [chatId] of connection [identity] holds unsent,
  /// as the chat was deleted.
  Future<void> forgetHermesChat(String identity, String chatId) {
    final scope = 'hermes:$identity';
    final chat = (scope, chatId);
    _goneHermesChats.add(chat);
    _hermesDeletes[chat] = hermesDeletes(identity, chatId) + 1;
    return deleteDraft(scope, chatId);
  }

  /// How often the Hermes chat [chatId] of connection [identity] was deleted, to
  /// be asked before it is read from the server ([hermesChatIsBack]).
  int hermesDeletes(String identity, String chatId) =>
      _hermesDeletes[('hermes:$identity', chatId)] ?? 0;

  /// The server has the Hermes chat [chatId] of connection [identity], also if
  /// it was deleted before: something else wrote to it since. False when it was
  /// deleted after the read that says so began at [deletes].
  bool hermesChatIsBack(
    String identity,
    String chatId, {
    required int deletes,
  }) {
    if (hermesDeletes(identity, chatId) != deletes) return false;
    _goneHermesChats.remove(('hermes:$identity', chatId));
    return true;
  }

  /// Deletes what the chats of a Hermes connection hold unsent, new ones too:
  /// nothing could show it again.
  Future<void> forgetHermesConnection(String identity) {
    _goneHermes.add(identity);
    return _deleteHermes((other) => other == identity);
  }

  /// The Hermes connection [identity] goes on as [renewed]: what its chats hold
  /// unsent, new ones too, is that one's.
  Future<void> renewHermesConnection(String identity, String renewed) =>
      attachedDatabase.transaction(() async {
        for (final (table, scope) in _unsent) {
          for (final one in await _hermesScopes(table, scope)) {
            if (hermesIdentityOf(one) != identity) continue;
            await customUpdate(
              'UPDATE ${table.actualTableName} SET ${scope.name} = ? '
              'WHERE ${scope.name} = ?',
              variables: [
                Variable(one.replaceFirst(identity, renewed)),
                Variable(one),
              ],
              updates: {table},
            );
          }
        }
      });

  /// Deletes what the chats of any Hermes connection but those of [saved] hold
  /// unsent.
  Future<void> keepHermesOf(Set<String> saved) =>
      _deleteHermes((identity) => !saved.contains(identity));

  /// The Hermes connections whose chats hold something unsent.
  Future<Set<String>> hermesIdentities() async => {
    for (final (table, scope) in _unsent)
      for (final one in await _hermesScopes(table, scope))
        ?hermesIdentityOf(one),
  };

  List<(TableInfo<Table, dynamic>, GeneratedColumn<String>)> get _unsent {
    final db = attachedDatabase;
    return [
      (composerDrafts, composerDrafts.scope),
      (db.composerItems, db.composerItems.scope),
      (db.composerRecordings, db.composerRecordings.scope),
    ];
  }

  Future<List<String>> _hermesScopes(
    TableInfo<Table, dynamic> table,
    GeneratedColumn<String> scope,
  ) =>
      (selectOnly(table, distinct: true)
            ..addColumns([scope])
            ..where(scope.like('hermes:%') | scope.like('new:hermes:%')))
          .map((row) => row.read(scope)!)
          .get();

  Future<void> _deleteHermes(bool Function(String identity) gone) async {
    final db = attachedDatabase;
    await db.transaction(() async {
      for (final (table, scope) in _unsent) {
        final going = [
          for (final one in await _hermesScopes(table, scope))
            if (hermesIdentityOf(one) case final identity? when gone(identity))
              one,
        ];
        if (going.isNotEmpty) {
          await (db.delete(table)..where((_) => scope.isIn(going))).go();
        }
      }
    });
  }

  Future<void> deleteDraft(String scope, String chatId) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    await attachedDatabase.composerRecordingsDao.discardChat(scope, resolved);
    await attachedDatabase.composerItemsDao.discardChat(scope, resolved);
    await (delete(composerDrafts)..where(
      (row) => row.scope.equals(scope) & row.chatId.equals(resolved),
    )).go();
    if (scope == 'chat') await _deleteExact(recoveredChatScope, resolved);
  });

  /// Runs inside the owning remap's transaction. Keep the newest input if
  /// a crash-recovered server identity already has a draft.
  Future<void> remapDraft(String scope, String localId, String serverId) async {
    await attachedDatabase.composerRecordingsDao.remap(
      scope,
      localId,
      serverId,
    );
    await attachedDatabase.composerItemsDao.remap(scope, localId, serverId);
    if (scope == 'chat') {
      final recovered = await _readExact(recoveredChatScope, localId);
      if (recovered != null) {
        final there = await _readExact(recoveredChatScope, serverId);
        await into(composerDrafts).insertOnConflictUpdate(
          ComposerDraftsCompanion.insert(
            scope: recoveredChatScope,
            chatId: serverId,
            content: _below(there?.content, recovered.content),
            updatedAt: recovered.updatedAt,
          ),
        );
        await _deleteExact(recoveredChatScope, localId);
      }
    }
    final source = await _readExact(scope, localId);
    if (source == null) return;
    final destination = await _readExact(scope, serverId);
    if (destination == null || source.updatedAt >= destination.updatedAt) {
      await saveDraft(
        scope: scope,
        chatId: serverId,
        content: source.content,
        updatedAt: source.updatedAt,
      );
    }
    await (delete(
          composerDrafts,
        )..where((row) => row.scope.equals(scope) & row.chatId.equals(localId)))
        .go();
  }
}
