import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:meta/meta.dart';

import '../../features/chat/composer/composer_draft_store.dart'
    show draftWithMessages;
import '../../features/chat/composer/stored_composer_item.dart';
import '../app_database.dart';

/// The words of a message from the press of Send until it is safe: stored in its
/// chat, or taken by its server. So are those that wait in a queue.
@immutable
final class SentWords {
  const SentWords(
    this.text, {
    this.plain = false,
    this.said,
    this.messageId,
    this.parentId,
    this.before = const [],
    this.startsChat,
    this.edit,
    this.place,
  });

  /// As they go back into the message box.
  final String text;

  /// Whether the host's drafts are plain texts (`draftWithMessages`).
  final bool plain;

  /// What the server was sent, where that is not [text].
  final String? said;

  /// What tells later that it was safe after all. The id it has if it is stored
  /// here.
  final String? messageId;

  /// The message it answers, and those that did [before]: with a server that
  /// gives it another id, one more with the same words is this one.
  final String? parentId;
  final List<String> before;

  /// The id its server gives the chat it starts.
  final String? startsChat;

  /// Where it goes as an edit, in a chat that only its server has: that place alone
  /// tells whether it was taken ([SentWordsRows.settleEdit]).
  final EditPlace? edit;

  /// Where it stands among those that wait in the same queue, if it does. No
  /// message box has had it since.
  final double? place;

  SentWords as({
    String? said,
    String? messageId,
    String? parentId,
    List<String>? before,
    String? startsChat,
  }) => SentWords(
    text,
    plain: plain,
    said: said ?? this.said,
    messageId: messageId ?? this.messageId,
    parentId: parentId ?? this.parentId,
    before: before ?? this.before,
    startsChat: startsChat ?? this.startsChat,
    edit: edit,
    place: place,
  );

  /// The same as an edit that goes to [goes]; null while that isn't known, when
  /// nothing has gone out yet.
  SentWords at(EditPlace? goes) => SentWords(
    text,
    plain: plain,
    said: said,
    messageId: messageId,
    parentId: parentId,
    before: before,
    startsChat: startsChat,
    edit: goes,
    place: place,
  );

  SentWords get _settled => SentWords(text, plain: plain, said: said);

  String _encode() => jsonEncode({
    'v': 1,
    'text': text,
    if (plain) 'plain': true,
    'said': ?said,
    'message': ?messageId,
    'parent': ?parentId,
    if (before.isNotEmpty) 'before': before,
    'startsChat': ?startsChat,
    'edit': ?edit?._toJson(),
    'place': ?place,
  });

  static SentWords? _decode(String content) {
    try {
      return switch (jsonDecode(content)) {
        {'v': 1, 'text': final String text} && final Map<String, dynamic> map =>
          SentWords(
            text,
            plain: map['plain'] == true,
            said: map['said'] as String?,
            messageId: map['message'] as String?,
            parentId: map['parent'] as String?,
            before: [...?(map['before'] as List?)?.whereType<String>()],
            startsChat: map['startsChat'] as String?,
            edit: EditPlace._of(map['edit']),
            place: (map['place'] as num?)?.toDouble(),
          ),
        _ => null,
      };
    } on Object {
      return null;
    }
  }
}

/// A question as Hermes has it: its row there, if rows have ids, and its text as the
/// chat shows it.
typedef HermesQuestion = ({int? row, String text});

/// Where an edited question goes in Hermes. That proves later whether it was taken:
/// not its words alone, which may have been asked elsewhere in the chat.
@immutable
final class EditPlace {
  /// Into its chat's session, in the place of [row] and all that follows it; of none
  /// where the question never was there. [seen] is the session's last row by then.
  const EditPlace.inside({this.row, this.seen})
    : session = null,
      behind = 0,
      on = null;

  /// Into [session], made for it alone, [behind] so many questions said before. That
  /// is [on] the connection whose drafts are so owned, which need not be the chat's.
  const EditPlace.into(String this.session, {this.behind = 0, this.on})
    : row = null,
      seen = null;

  final int? row;
  final int? seen;
  final String? session;
  final int behind;
  final String? on;

  /// Whether the edit to [now] is among the [questions] of its session, which are
  /// all that session has.
  bool isTakenIn(List<HermesQuestion> questions, String now) {
    bool has(HermesQuestion? question) => question?.text.trim() == now.trim();
    if (session != null) return questions.skip(behind).any(has);
    // Its place was not cut.
    if (row != null && questions.any((question) => question.row == row)) {
      return false;
    }
    return has(
      questions
          .where((question) => (question.row ?? 0) > (seen ?? 0))
          .firstOrNull,
    );
  }

  Map<String, Object?> _toJson() => {
    'row': ?row,
    'seen': ?seen,
    'session': ?session,
    if (behind > 0) 'behind': behind,
    'on': ?on,
  };

  static EditPlace? _of(Object? json) => switch (json) {
    {'session': final String session} && final Map<String, dynamic> map =>
      EditPlace.into(
        session,
        behind: map['behind'] as int? ?? 0,
        on: map['on'] as String?,
      ),
    final Map<String, dynamic> map => EditPlace.inside(
      row: map['row'] as int?,
      seen: map['seen'] as int?,
    ),
    _ => null,
  };
}

/// Between the scope of the draft that a message was sent from and its id. Whose
/// draft it is still shows at the start (`ComposerDraftsDao.hermesOwnerOf`).
const _mark = ':sent:';
const _idLength = 36;

/// Sent messages are kept in the drafts' own tables, beside the draft each came
/// from: whatever moves or deletes that takes them along.
extension SentWordsRows on AppDatabase {
  static String _scopeOf(String id, String scope) {
    assert(id.length == _idLength);
    return '$scope$_mark$id';
  }

  static String _idIn(String scope) =>
      scope.substring(scope.length - _idLength);

  /// Whether [column] is the scope of a message sent from the draft scope [from].
  static Expression<bool> _sentFrom(
    GeneratedColumn<String> column,
    String from,
  ) {
    final start = '$from$_mark';
    return column.substr(1, start.length).equals(start) &
        column.length.equals(start.length + _idLength);
  }

  /// Whether [column] is message [id]'s, whichever draft that is from by now.
  static Expression<bool> _isOf(GeneratedColumn<String> column, String id) =>
      column.like('%$_mark$id');

  /// [words] are on their way from the draft [scope]/[chatId], with what is
  /// stored beside its words, unless not [withItems]. With [takes] that is out of
  /// the draft then. [model] is the one they are sent to, as it is stored: never
  /// the draft's, which can be for another. Nor is what was picked in plain words:
  /// that is [picked], as [StoredPicks] has it.
  Future<void> putSentWords(
    String id,
    String scope,
    String chatId,
    SentWords words, {
    required bool withItems,
    required bool takes,
    String? picked,
    String? model,
    String? typedFrom,
  }) => transaction(() async {
    final resolved = await composerDraftsDao.resolveChatId(scope, chatId);
    if (await composerDraftsDao.chatGone(scope, resolved)) return;
    final own = _scopeOf(id, scope);
    await into(composerDrafts).insertOnConflictUpdate(
      ComposerDraftsCompanion.insert(
        scope: own,
        chatId: resolved,
        content: words._encode(),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    final beside = await composerItemsDao.read(scope, resolved);
    await composerItemsDao.replace(own, resolved, [
      if (withItems)
        ...beside.where(
          (item) => !StoredComposerModel.isOne(item) && !StoredPicks.isOne(item),
        ),
      ?picked,
      ?model,
    ]);
    if (takes) await _take(scope, resolved, words, typedFrom: typedFrom);
    if (takes && withItems) await composerItemsDao.discardChat(scope, resolved);
  });

  /// [words] are out of the draft [scope]/[chatId], unless that is newer, or says
  /// [typedFrom]: what they were typed from.
  Future<void> _take(
    String scope,
    String chatId,
    SentWords words, {
    String? typedFrom,
  }) async {
    // Stored a moment after it is typed, the draft can be behind the message.
    final draft = await composerDraftsDao.readDraft(scope, chatId);
    final typed = draft?.content.trim();
    if (draft != null &&
        typed != null &&
        (typed == typedFrom?.trim() ||
            words.text.startsWith(typed) ||
            // A plain draft has what was picked by its name.
            words.plain &&
                draftWithMessages('', [words.text], plain: true)
                    .startsWith(typed))) {
      await composerDraftsDao.saveDraft(
        scope: scope,
        chatId: chatId,
        content: '',
        updatedAt: draft.updatedAt,
      );
      // What was picked in them goes with them: else it would be the next ones'.
      final beside = await composerItemsDao.read(scope, chatId);
      if (beside.any(StoredPicks.isOne)) {
        await composerItemsDao.replace(scope, chatId, [
          ...beside.where((item) => !StoredPicks.isOne(item)),
        ]);
      }
    }
  }

  /// Message [id] waits in the queue of the chat whose draft is [scope]/[chatId],
  /// with [items] beside its words. A chat that isn't stored yet has no draft of
  /// its own: until it is ([placeWaitingWords]) they are New Chat's, with the
  /// [model] they are for. With [takes] both are out of the draft then, and what
  /// else came into that stays. Whether they are where they belong.
  Future<bool> putWaitingWords(
    String id,
    String scope,
    String chatId,
    SentWords words,
    List<String> items, {
    required String? model,
    bool takes = false,
  }) => transaction(() async {
    await dropSentWords(id);
    final resolved = await composerDraftsDao.resolveChatId(scope, chatId);
    final gone = await composerDraftsDao.chatGone(scope, resolved);
    final deleted =
        gone &&
        (scope != 'chat' || await chatsDao.getChat(resolved) != null);
    if (deleted) return true;
    final own = _scopeOf(id, gone ? 'new:' : scope);
    final place = gone ? '' : resolved;
    await into(composerDrafts).insert(
      ComposerDraftsCompanion.insert(
        scope: own,
        chatId: place,
        content: words._encode(),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await composerItemsDao.replace(own, place, [
      ...items,
      if (gone) ?model,
    ]);
    if (takes) {
      await _take(scope, resolved, words);
      final left = await composerItemsDao.read(scope, resolved);
      for (final item in items) {
        final at = left.indexWhere((other) => sameComposerItem(other, item));
        if (at >= 0) left.removeAt(at);
      }
      final only = left.every(StoredComposerModel.isOne);
      await composerItemsDao.replace(scope, resolved, only ? const [] : left);
    }
    return !gone;
  });

  /// Message [id], which waited with New Chat's draft, is chat [chatId]'s once
  /// that is stored. Whether nothing is left to be done.
  Future<bool> placeWaitingWords(String id, String chatId) =>
      transaction(() async {
        final resolved = await composerDraftsDao.resolveChatId('chat', chatId);
        final chat = await chatsDao.getChat(resolved);
        if (chat == null) return false;
        if (chat.deleted) {
          await dropSentWords(id);
          return true;
        }
        final row = await (select(
          composerDrafts,
        )..where((row) => _isOf(row.scope, id))).getSingleOrNull();
        if (row == null) return true;
        final items = await composerItemsDao.read(row.scope, row.chatId);
        await dropSentWords(id);
        final own = _scopeOf(id, 'chat');
        await into(composerDrafts).insert(
          ComposerDraftsCompanion.insert(
            scope: own,
            chatId: resolved,
            content: row.content,
            updatedAt: row.updatedAt,
          ),
        );
        await composerItemsDao.replace(own, resolved, [
          ...items.where((item) => !StoredComposerModel.isOne(item)),
        ]);
        return true;
      });

  /// Message [id] has [items] beside its words, too, if it is still kept.
  Future<void> addSentItems(String id, List<String> items) =>
      transaction(() async {
        final row = await (select(
          composerDrafts,
        )..where((row) => _isOf(row.scope, id))).getSingleOrNull();
        if (row == null) return;
        await composerItemsDao.replace(row.scope, row.chatId, [
          ...await composerItemsDao.read(row.scope, row.chatId),
          ...items,
        ]);
      });

  /// Tells more of message [id], if it is still kept.
  Future<void> updateSentWords(String id, SentWords words) =>
      (update(composerDrafts)..where((row) => _isOf(row.scope, id)))
          .write(ComposerDraftsCompanion(content: Value(words._encode())));

  /// Message [id] is safe, or its words are in a message box: nothing of it is
  /// kept.
  Future<void> dropSentWords(String id) => transaction(() async {
    await (delete(composerDrafts)..where((row) => _isOf(row.scope, id))).go();
    await (delete(composerItems)..where((row) => _isOf(row.scope, id))).go();
  });

  /// What was sent from the draft [scope]/[chatId] and is not known to be safe,
  /// the oldest first and what waited in a queue last, but for [going]. Each is out
  /// of here with this, or those of [only]: those that turn out to be safe are left
  /// out, and gone.
  Future<List<({String id, SentWords words, List<String> items})>>
  takeSentWords(
    String scope,
    String chatId, {
    required Set<String> going,
    Set<String>? only,
  }) => transaction(() async {
    final resolved = await composerDraftsDao.resolveChatId(scope, chatId);
    final rows =
        await (select(composerDrafts)
              ..where(
                (row) =>
                    row.chatId.equals(resolved) & _sentFrom(row.scope, scope),
              )
              ..orderBy([(row) => OrderingTerm.asc(row.updatedAt)]))
            .get();
    final kept = [
      for (final (at, row) in rows.indexed)
        (at: at, row: row, words: SentWords._decode(row.content)),
    ]..sort((one, other) {
        final (first, second) = (one.words?.place, other.words?.place);
        return switch ((first, second)) {
          (null, final _?) => -1,
          (final _?, null) => 1,
          (final first?, final second?) when first != second =>
            first.compareTo(second),
          _ => one.at.compareTo(other.at),
        };
      });
    final taken = <({String id, SentWords words, List<String> items})>[];
    for (final (at: _, :row, :words) in kept) {
      final id = _idIn(row.scope);
      if (going.contains(id)) continue;
      // Its chat was not read yet since.
      if (words?.edit != null) continue;
      if (words != null && !await _isSafe(words, resolved)) {
        if (only?.contains(id) == false) continue;
        taken.add((
          id: id,
          words: words,
          items: await composerItemsDao.read(row.scope, resolved),
        ));
      }
      await dropSentWords(id);
    }
    return taken;
  });

  /// Those of the messages [ids] that were sent from the draft [scope]/[chatId].
  Future<List<({SentWords words, List<String> items})>> sentWordsFrom(
    String scope,
    String chatId, {
    required Set<String> ids,
  }) async {
    if (ids.isEmpty) return const [];
    final resolved = await composerDraftsDao.resolveChatId(scope, chatId);
    final rows =
        await (select(composerDrafts)..where(
              (row) =>
                  row.chatId.equals(resolved) & _sentFrom(row.scope, scope),
            ))
            .get();
    return [
      for (final row in rows)
        if (ids.contains(_idIn(row.scope)))
          if (SentWords._decode(row.content) case final words?)
            (
              words: words,
              items: await composerItemsDao.read(row.scope, resolved),
            ),
    ];
  }

  /// Whether a message sent from the draft [scope]/[chatId] is kept. With [but]
  /// only an edit counts, or one of those, which are on their way.
  Future<bool> keepsSentWords(
    String scope,
    String chatId, {
    Set<String>? but,
  }) async {
    final resolved = await composerDraftsDao.resolveChatId(scope, chatId);
    final rows =
        await (select(composerDrafts)..where(
              (row) =>
                  row.chatId.equals(resolved) & _sentFrom(row.scope, scope),
            ))
            .get();
    return rows.any(
      (row) =>
          but == null ||
          but.contains(_idIn(row.scope)) ||
          SentWords._decode(row.content)?.edit != null,
    );
  }

  /// The edits sent in chat [scope]/[chatId], but for [going], that nobody has said
  /// yet whether its server took them.
  Future<Map<String, SentWords>> unsettledEdits(
    String scope,
    String chatId, {
    required Set<String> going,
  }) async {
    final resolved = await composerDraftsDao.resolveChatId(scope, chatId);
    final rows =
        await (select(composerDrafts)..where(
              (row) =>
                  row.chatId.equals(resolved) & _sentFrom(row.scope, scope),
            ))
            .get();
    return {
      for (final row in rows)
        if (SentWords._decode(row.content) case final words?
            when words.edit != null && !going.contains(_idIn(row.scope)))
          _idIn(row.scope): words,
    };
  }

  /// The server has edit [id], or doesn't: its words are to go back then.
  Future<void> settleEdit(String id, SentWords words, {required bool taken}) =>
      taken ? dropSentWords(id) : updateSentWords(id, words._settled);

  Future<bool> _isSafe(SentWords words, String chatId) async {
    if (words.startsChat case final chat?
        when await chatsDao.getChat(chat) != null) {
      return true;
    }
    if (words.messageId case final id?) {
      final stored =
          await (select(messages)
                ..where((row) => row.id.equals(id))
                ..limit(1))
              .get();
      if (stored.isNotEmpty) return true;
    }
    final parent = words.parentId;
    if (parent == null) return false;
    final since =
        await (select(messages)
              ..where(
                (row) =>
                    row.chatId.equals(chatId) &
                    row.parentId.equals(parent) &
                    row.role.equals('user') &
                    row.content.equals(words.said ?? words.text) &
                    row.id.isNotIn(words.before),
              )
              ..limit(1))
            .get();
    return since.isNotEmpty;
  }

  /// What was sent from the draft [scope]/[chatId] belongs to [toScope]/[toChatId]
  /// from now on.
  Future<void> moveSentWords(
    String scope,
    String chatId,
    String toScope,
    String toChatId,
  ) => transaction(() async {
    final rows =
        await (select(composerDrafts)..where(
              (row) => row.chatId.equals(chatId) & _sentFrom(row.scope, scope),
            ))
            .get();
    for (final row in rows) {
      // An edit's words stay with the chat that has the question. The session it
      // goes into, by which that chat is known from then on, may never get it.
      if (SentWords._decode(row.content)?.edit?.session case final session?
          when toChatId.endsWith(session)) {
        continue;
      }
      final id = _idIn(row.scope);
      final to = _scopeOf(id, toScope);
      await (update(composerDrafts)..where(
            (kept) => kept.scope.equals(row.scope) & kept.chatId.equals(chatId),
          ))
          .write(
            ComposerDraftsCompanion(scope: Value(to), chatId: Value(toChatId)),
          );
      await composerItemsDao.move(row.scope, chatId, to, toChatId);
    }
  });

  /// The draft [scope]/[chatId] is deleted, with all that was sent from it.
  Future<void> discardSentWords(String scope, String chatId) async {
    await (delete(composerDrafts)..where(
          (row) => row.chatId.equals(chatId) & _sentFrom(row.scope, scope),
        ))
        .go();
    await (delete(composerItems)..where(
          (row) => row.chatId.equals(chatId) & _sentFrom(row.scope, scope),
        ))
        .go();
  }
}
