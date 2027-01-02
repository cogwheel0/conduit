import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/composer_drafts.dart';
import 'outbox_kept_deletes.dart';
import 'sent_words.dart';

part 'composer_drafts_dao.g.dart';

@DriftAccessor(tables: [ComposerDrafts])
class ComposerDraftsDao extends DatabaseAccessor<AppDatabase>
    with _$ComposerDraftsDaoMixin, LastingWatches {
  ComposerDraftsDao(super.db);

  /// The scope of words the sync gave back to a chat's draft (the question
  /// of a queued turn the server's copy of the chat could not keep), kept
  /// apart from the `chat` row a composer reads and writes. Nothing shows
  /// them yet: they wait in storage, following their chat.
  static const String recoveredChatScope = 'chatRecovered';

  /// Where the open edits of messages are, for the box whose draft is
  /// [scope]/[chatId]: apart from that draft, and gone with it. Null where none
  /// are kept.
  static ({String scope, String chatId})? _editsOf(
    String scope,
    String chatId,
  ) => switch (scope.split(':').first) {
    'chat' || 'hermes' => (scope: '$scope:edits', chatId: chatId),
    'channel' => (scope: scope, chatId: 'edits'),
    _ => null,
  };

  /// The open edits of the chat or channel whose draft is [scope]/[chatId], as
  /// [saveEdits] was given them.
  Future<String?> readEdits(String scope, String chatId) =>
      attachedDatabase.transaction(() async {
        final resolved = await resolveChatId(scope, chatId);
        final place = _editsOf(scope, resolved);
        if (place == null) return null;
        return (await _readExact(place.scope, place.chatId))?.content;
      });

  /// Nothing of a chat that is gone.
  Future<void> saveEdits({
    required String scope,
    required String chatId,
    required String content,
    required int updatedAt,
  }) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    final place = _editsOf(scope, resolved);
    if (place == null) return;
    if (content.isEmpty || await chatGone(scope, resolved)) {
      await _deleteExact(place.scope, place.chatId);
      return;
    }
    await into(composerDrafts).insertOnConflictUpdate(
      ComposerDraftsCompanion.insert(
        scope: place.scope,
        chatId: place.chatId,
        content: content,
        updatedAt: updatedAt,
      ),
    );
  });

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

  /// The words of the draft [scope]/[chatId] are [toScope]'s, which had none.
  Future<void> moveDraft(
    String scope,
    String chatId,
    String toScope, {
    required int updatedAt,
  }) async {
    final row = await _readExact(scope, chatId);
    if (row == null) return;
    await saveDraft(
      scope: toScope,
      chatId: chatId,
      content: row.content,
      updatedAt: updatedAt,
    );
    await _deleteExact(scope, chatId);
  }

  Future<void> _moveExact(String scope, String from, String to) async {
    final row = await _readExact(scope, from);
    if (row == null || from == to) return;
    await into(
      composerDrafts,
    ).insertOnConflictUpdate(row.toCompanion(true).copyWith(chatId: Value(to)));
    await _deleteExact(scope, from);
  }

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
        taken(scope) && !_isGone(scope);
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
      return _goneHermesChats.contains((scope, chatId)) || _isGone(scope);
    }
    final chat = await attachedDatabase.chatsDao.getChat(chatId);
    // Its server may still refuse to delete it.
    return chat == null ||
        chat.deleted &&
            !await attachedDatabase.outboxDao.waitsForDelete(chatId);
  }

  /// The Hermes chats deleted since the app started. They have no row here to
  /// ask, and a write begun before then can still come. Such an id can be back
  /// ([hermesChatIsBack]).
  final _goneHermesChats = <(String scope, String chatId)>{};

  /// How often each Hermes chat was deleted.
  final _hermesDeletes = <(String scope, String chatId), int>{};

  /// Whose the drafts in [scope] are, a Hermes connection's chats' or its new
  /// ones' (`resolveComposerDraftContext`'s scopes): `draftOwner` of
  /// `HermesConnectionStore`. Null for any other scope.
  static String? hermesOwnerOf(String scope) => switch (scope.split(':')) {
    // A folder's id can have colons of its own, and the scope of a message sent
    // from there goes on ([SentWordsRows]).
    ['hermes', final owner, ...] ||
    ['new', 'hermes', final owner, _, ...] => owner,
    _ => null,
  };

  Future<void> deleteChatDraft(String chatId) => deleteDraft('chat', chatId);

  /// Deletes what Hermes chat [chatId] of the owner [owner] holds unsent,
  /// as the chat was deleted.
  Future<void> forgetHermesChat(String owner, String chatId) {
    final scope = 'hermes:$owner';
    final chat = (scope, chatId);
    _goneHermesChats.add(chat);
    _hermesDeletes[chat] = hermesDeletes(owner, chatId) + 1;
    return deleteDraft(scope, chatId);
  }

  /// How often the Hermes chat [chatId] of the owner [owner] was deleted, to
  /// be asked before it is read from the server ([hermesChatIsBack]).
  int hermesDeletes(String owner, String chatId) =>
      _hermesDeletes[('hermes:$owner', chatId)] ?? 0;

  /// The server has the Hermes chat [chatId] of the owner [owner], also if
  /// it was deleted before: something else wrote to it since. False when it was
  /// deleted after the read that says so began at [deletes].
  bool hermesChatIsBack(
    String owner,
    String chatId, {
    required int deletes,
  }) {
    if (hermesDeletes(owner, chatId) != deletes) return false;
    _goneHermesChats.remove(('hermes:$owner', chatId));
    return true;
  }

  /// Whether nobody has the drafts of a Hermes owner any more. Asked at each
  /// write, too: one begun before that can still come.
  bool Function(String owner) _hermesGone = (_) => false;

  /// Deletes what is unsent for the Hermes owners that are [gone], and takes
  /// nothing more for one that is from now on.
  Future<void> clearHermes(bool Function(String owner) gone) {
    _hermesGone = gone;
    return _deleteHermes(gone);
  }

  bool _isGone(String scope) => switch (hermesOwnerOf(scope)) {
    final owner? => _hermesGone(owner),
    null => false,
  };

  /// The owners of what Hermes chats hold unsent.
  Future<Set<String>> hermesOwners() async => {
    for (final (table, scope) in _unsent)
      for (final one in await _hermesScopes(table, scope))
        ?hermesOwnerOf(one),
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

  Future<void> _deleteHermes(bool Function(String owner) gone) async {
    final db = attachedDatabase;
    await db.transaction(() async {
      for (final (table, scope) in _unsent) {
        final going = [
          for (final one in await _hermesScopes(table, scope))
            if (hermesOwnerOf(one) case final owner? when gone(owner))
              one,
        ];
        if (going.isNotEmpty) {
          await (db.delete(table)..where((_) => scope.isIn(going))).go();
        }
      }
    });
  }

  /// Deletes every draft in [scope], with what it holds beside its words.
  Future<void> deleteDraftsIn(String scope) =>
      attachedDatabase.transaction(() async {
        for (final (table, column) in _unsent) {
          await (attachedDatabase.delete(
            table,
          )..where((_) => column.equals(scope))).go();
        }
      });

  Future<void> deleteDraft(String scope, String chatId) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    await attachedDatabase.composerRecordingsDao.discardChat(scope, resolved);
    await attachedDatabase.composerItemsDao.discardChat(scope, resolved);
    await (delete(composerDrafts)..where(
      (row) => row.scope.equals(scope) & row.chatId.equals(resolved),
    )).go();
    await attachedDatabase.discardSentWords(scope, resolved);
    if (scope == 'chat') await _deleteExact(recoveredChatScope, resolved);
    if (_editsOf(scope, resolved) case final edits?
        when edits.scope != scope) {
      await _deleteExact(edits.scope, edits.chatId);
    }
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
    await attachedDatabase.moveSentWords(scope, localId, scope, serverId);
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
    if (_editsOf(scope, localId) case final edits? when edits.scope != scope) {
      await _moveExact(edits.scope, localId, serverId);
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
