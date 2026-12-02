import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/composer_drafts.dart';

part 'composer_drafts_dao.g.dart';

@DriftAccessor(tables: [ComposerDrafts])
class ComposerDraftsDao extends DatabaseAccessor<AppDatabase>
    with _$ComposerDraftsDaoMixin {
  ComposerDraftsDao(super.db);

  /// The scope of words the sync gave back to a chat's draft (a turn it
  /// could not keep), kept apart from the `chat` row a composer writes until
  /// a composer opens the chat ([readDraftOnOpen]).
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
            // Trimmed once, as kept: what a read offers is then exactly
            // what this row begins with, whatever is kept after it.
            content: _below(kept?.content, words.trimRight()),
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      });

  /// [readDraft] as a composer opening the chat reads it: with the words
  /// the sync gave back joined as the composer's host joins them to its own
  /// draft form ([join]: the draft stored, or null, and the words; null when
  /// it cannot read that draft), and those words ([recovered]: null when
  /// none were joined). Nothing is written: the words stay apart, where a
  /// composer's own saves never touch them, until a save that holds them
  /// takes them ([saveDraft]'s `takeRecovered`).
  Future<({String? content, String? recovered, String? draft})>
  readDraftOnOpen(
    String scope,
    String chatId, {
    required String? Function(String? draft, String words) join,
  }) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    final draft = (await _readExact(scope, resolved))?.content;
    if (scope != 'chat') {
      return (content: draft, recovered: null, draft: draft);
    }
    final kept = await _readExact(recoveredChatScope, resolved);
    final joined = kept == null ? null : join(draft, kept.content);
    if (joined == null) return (content: draft, recovered: null, draft: draft);
    return (content: joined, recovered: kept!.content, draft: draft);
  });

  /// The words given back to chat [chatId]'s draft that wait, if any.
  Future<({String? words, String? draft})> readRecovered(String chatId) =>
      attachedDatabase.transaction(() async {
        final resolved = await resolveChatId('chat', chatId);
        return (
          words: (await _readExact(recoveredChatScope, resolved))?.content,
          draft: (await _readExact('chat', resolved))?.content,
        );
      });

  /// [kept] less the words [taken] it began with (`''` when that was all),
  /// or null when it does not begin with them.
  static String? _after(String kept, String taken) {
    if (kept == taken) return '';
    final lead = '$taken\n\n';
    return kept.startsWith(lead) ? kept.substring(lead.length) : null;
  }

  /// Waiting words [above] with [words] kept after them: [above] as it is,
  /// so each offer stays the exact beginning of what waits ([_after]).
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

  Future<ComposerDraft?> _readExact(String scope, String chatId) =>
      (select(composerDrafts)..where(
            (row) => row.scope.equals(scope) & row.chatId.equals(chatId),
          ))
          .getSingleOrNull();

  /// [takeRecovered]: words the sync gave back that this save holds, as a
  /// read offered them; they are dropped with it, while still exactly those
  /// (more given back since stay). [takenFrom]: the draft that read saw. A
  /// draft stored since then (another window's) is never replaced by this
  /// older text: the words, if they still wait, are joined below that draft
  /// instead ([rejoin], the host's join), and if another save took them the
  /// stored draft is left as it is. Answers with the text now stored.
  Future<String> saveDraft({
    required String scope,
    required String chatId,
    required String content,
    required int updatedAt,
    String? takeRecovered,
    ({String? draft})? takenFrom,
    String? Function(String? draft, String words)? rejoin,
  }) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    var stored = content;
    if (scope == 'chat' && takeRecovered != null) {
      // Words given back since that read stay, for the next one.
      final kept = await _readExact(recoveredChatScope, resolved);
      final since = kept == null ? null : _after(kept.content, takeRecovered);
      final now = (await _readExact(scope, resolved))?.content;
      if (takenFrom != null && now != takenFrom.draft) {
        final joined = since == null ? null : rejoin?.call(now, takeRecovered);
        if (joined == null) return now ?? '';
        stored = joined;
      }
      if (since != null && since.isEmpty) {
        await _deleteExact(recoveredChatScope, resolved);
      } else if (since != null) {
        await into(composerDrafts)
            .insertOnConflictUpdate(kept!.copyWith(content: since));
      }
    }
    if (scope == 'chat' && stored.isNotEmpty) {
      final chat = await attachedDatabase.chatsDao.getChat(resolved);
      if (chat == null || chat.deleted) {
        throw StateError('The chat is no longer available for draft edits');
      }
    }
    if (stored.isEmpty) {
      await (delete(composerDrafts)..where(
            (row) => row.scope.equals(scope) & row.chatId.equals(resolved),
          ))
          .go();
      return stored;
    }
    await into(composerDrafts).insertOnConflictUpdate(
      ComposerDraftsCompanion.insert(
        scope: scope,
        chatId: resolved,
        content: stored,
        updatedAt: updatedAt,
      ),
    );
    return stored;
  });

  Future<void> deleteChatDraft(String chatId) => deleteDraft('chat', chatId);

  Future<void> deleteDraft(String scope, String chatId) => attachedDatabase.transaction(() async {
    final resolved = await resolveChatId(scope, chatId);
    await attachedDatabase.composerRecordingsDao.discardChat(scope, resolved);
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
