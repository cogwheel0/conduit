import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:drift/drift.dart' show TableUpdateQuery;

import '../../../database/app_database.dart';
import '../../../utils/debug_logger.dart';
import 'composer_recording_store.dart';

/// What a text the app put in lies over, until that is sent or emptied: the
/// [draft] that was there, and its recordings, those begun by [since]. With no
/// draft it is the recordings alone, if there are any.
typedef CoveredDraft = ({String? draft, DateTime since});

/// The draft [shown], as it is stored while it covers another one.
String coverDraft(String shown, CoveredDraft? covered) {
  if (covered == null) return shown;
  if (shown.isEmpty) return covered.draft ?? '';
  final draft = _draftMap(shown);
  if (draft == null) return shown;
  return jsonEncode({
    ...draft,
    'covered': {
      ..._draftMap(covered.draft ?? '') ?? const {'v': 1, 'text': ''},
      'since': covered.since.millisecondsSinceEpoch,
    },
  });
}

/// What [coverDraft] joined. A draft that can't be read is left out: it is the
/// whole draft once the text over it is gone. One stored without its time has
/// every recording there is by now.
({String shown, CoveredDraft? covered}) uncoverDraft(String stored) {
  final draft = _draftMap(stored);
  if (draft == null || !draft.containsKey('covered')) {
    return (shown: stored, covered: null);
  }
  final covered = draft.remove('covered');
  final since = covered is Map ? covered.remove('since') : null;
  return (
    shown: jsonEncode(draft),
    covered: (
      draft: switch (covered) {
        {'v': 1, 'text': final String text} when text.isNotEmpty => jsonEncode(
          covered,
        ),
        _ => null,
      },
      since: since is int
          ? DateTime.fromMillisecondsSinceEpoch(since)
          : clock.now(),
    ),
  );
}

/// [stored] once [draft] is out of it: what that covered, or what covers it.
/// Null when it is neither shown nor covered there.
String? takeDraftOut(String stored, String draft) {
  final (:shown, :covered) = uncoverDraft(stored);
  if (shown == draft) return covered?.draft ?? '';
  return covered?.draft == draft ? shown : null;
}

/// One draft of both, [below] on a new line under [above], or behind [between];
/// one that can't be read is left out.
String? joinDrafts(String? above, String? below, {String between = '\n'}) {
  final (first, second) = (_written(above), _written(below));
  if (first == null) return second == null ? null : below;
  if (second == null) return above;
  final shift = '${first['text']}'.length + between.length;
  return jsonEncode({
    ...first,
    'text': '${first['text']}$between${second['text']}',
    'mentions': [
      ...?first['mentions'] as List?,
      for (final mention in second['mentions'] as List? ?? const [])
        if (mention case {'start': final int start, 'end': final int end})
          {...mention, 'start': start + shift, 'end': end + shift},
    ],
  });
}

/// [draft] with the plain [words] a blank line below its own, or null when it
/// has none.
String? draftWithWords(String draft, String words) => _written(draft) == null
    ? null
    : joinDrafts(draft, jsonEncode({'v': 1, 'text': '\n$words'}));

/// Whether [draft] says what [words] does, or ends with it as [joinDrafts]
/// joins them. A mention's text does not tell whom it names.
bool draftHolds(String? draft, String words) {
  if (draft == words) return true;
  final (all, end) = (_written(draft), _written(words));
  return all != null &&
      end != null &&
      (end['mentions'] as List? ?? const []).isEmpty &&
      '\n${all['text']}'.endsWith('\n${end['text']}');
}

Map<String, dynamic>? _written(String? stored) =>
    switch (_draftMap(stored ?? '')) {
      {'v': 1, 'text': final String text} && final draft when text.isNotEmpty =>
        draft,
      _ => null,
    };

/// The draft stored as [row] with messages behind it that were written, but not
/// sent: [texts], as they would go out, a blank line between them. [plain] where
/// the host's drafts are plain texts. Of a text that covers a draft, they are
/// behind the text, which is what the box shows.
String draftWithMessages(
  String row,
  Iterable<String> texts, {
  bool plain = false,
}) {
  final written = texts.where((text) => text.trim().isNotEmpty);
  if (written.isEmpty) return row;
  if (plain) return [if (row.trim().isNotEmpty) row, ...written].join('\n\n');
  final (:shown, :covered) = uncoverDraft(row);
  final below = written
      .map(_draftOfMessage)
      .reduce((above, below) => joinDrafts(above, below, between: '\n\n')!);
  return coverDraft(joinDrafts(shown, below, between: '\n\n')!, covered);
}

/// What was picked in the box as the message has it (`ComposerMention.wireToken`).
final _picked = RegExp(r'<(?:@([MUC]):|\$)([^|>]+)\|([^>]+)>');

String _draftOfMessage(String message) {
  final text = StringBuffer();
  final mentions = <Map<String, Object?>>[];
  var from = 0;
  for (final match in _picked.allMatches(message)) {
    text.write(message.substring(from, match.start));
    from = match.end;
    final (idType, id, label) = (match[1], match[2]!, match[3]!);
    final start = text.length;
    text.write('${idType == null ? r'$' : '@'}$label');
    mentions.add({
      'start': start,
      'end': text.length,
      'idType': idType ?? 'M',
      'id': id,
      'label': label,
      'kind': idType == null ? 'skill' : 'entity',
    });
  }
  text.write(message.substring(from));
  return jsonEncode({'v': 1, 'text': '$text', 'mentions': mentions});
}

Map<String, dynamic>? _draftMap(String stored) {
  try {
    final draft = jsonDecode(stored);
    return draft is Map<String, dynamic> ? draft : null;
  } on FormatException {
    return null;
  }
}

/// Serializes input writes so a slow older edit cannot replace a newer one.
/// The DAO is captured from the owning account's database, never resolved
/// again after an asynchronous boundary.
class ComposerDraftStore {
  /// Before the first write, what is unsent for a Hermes connection that isn't
  /// saved any more goes: a connection can be deleted while this account's
  /// storage isn't open, and deleting can fail. No read finds it meanwhile, so
  /// none waits for that. [savedHermes] are the identities of the saved ones,
  /// null while they can't be told.
  ComposerDraftStore(this._database, {Set<String>? Function()? savedHermes})
    : _savedHermes = savedHermes;

  final AppDatabase _database;
  final Set<String>? Function()? _savedHermes;
  late final recordings = ComposerRecordingStore(_database);

  /// The writes under way; none before the first.
  Future<void>? _pending;
  late final Future<void> _goneCleared = _clearGoneHermes();

  Future<void> _clearGoneHermes() async {
    final saved = _savedHermes?.call();
    if (saved == null) return;
    try {
      await _database.composerDraftsDao.keepHermesOf(saved);
    } catch (error) {
      DebugLogger.warning(
        'gone-hermes-drafts-not-deleted',
        scope: 'chat/composer-draft',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  int _lastUpdatedAt = 0;

  Future<String?> read(String scope, String chatId) async {
    await _pending;
    return (await _database.composerDraftsDao.readDraft(
      scope,
      chatId,
    ))?.content;
  }

  Future<String> resolveChatId(String scope, String chatId) =>
      _database.composerDraftsDao.resolveChatId(scope, chatId);

  int _stamp() => _lastUpdatedAt = math.max(
    DateTime.now().millisecondsSinceEpoch,
    _lastUpdatedAt + 1,
  );

  /// Saves what [content] makes of the row as it is.
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content,
  ) {
    final updatedAt = _stamp();
    return _queue(
      () => _database.transaction(() async {
        final row = await _database.composerDraftsDao.readDraft(scope, chatId);
        await _database.composerDraftsDao.saveDraft(
          scope: scope,
          chatId: chatId,
          content: content(row?.content ?? ''),
          updatedAt: updatedAt,
        );
      }),
    );
  }

  /// What the draft holds beside its words, each as `StoredComposerItem.encode`
  /// gave it.
  Future<List<String>> readItems(String scope, String chatId) async {
    await _pending;
    return _database.composerItemsDao.read(scope, chatId);
  }

  Future<void> saveItems(String scope, String chatId, List<String> items) =>
      _queue(() => _database.composerItemsDao.replace(scope, chatId, items));

  /// Runs [work], which ends before the account's storage is closed: what is
  /// made ready to be stored counts, too.
  Future<void> whileOpen(Future<void> Function() work) =>
      _database.trackComposerDraftWrite(work);

  /// [saveItems] within [whileOpen], also when the storage waits to be closed.
  Future<void> putItems(String scope, String chatId, List<String> items) =>
      _inTurn(() => _database.composerItemsDao.replace(scope, chatId, items));

  /// [putItems], and makes [words] of the draft's row: all of it, or nothing.
  /// [stored] is called once it is, before any later write.
  Future<void> putWithWords(
    String scope,
    String chatId,
    List<String> items,
    String Function(String row) words, {
    void Function()? stored,
  }) {
    final updatedAt = _stamp();
    return _inTurn(() async {
      await _database.transaction(() async {
        await _database.composerItemsDao.replace(scope, chatId, items);
        final drafts = _database.composerDraftsDao;
        final row = await drafts.readDraft(scope, chatId);
        await drafts.saveDraft(
          scope: scope,
          chatId: chatId,
          content: words(row?.content ?? ''),
          updatedAt: updatedAt,
        );
      });
      stored?.call();
    });
  }

  /// Done once a chat of this account is stored, changed or deleted.
  Future<void> get chatsChanged => _database
      .tableUpdates(TableUpdateQuery.onTable(_database.chats))
      .first;

  /// Whether the chat [chatId] is stored, under this id or its later one.
  Future<bool> holdsChat(String chatId) async =>
      await chatDeleted(chatId) != null;

  /// Whether the chat [chatId] was deleted here; null where it is not stored.
  Future<bool?> chatDeleted(String chatId) async => (await _database.chatsDao
          .getChat(await resolveChatId('chat', chatId)))
      ?.deleted;

  /// The stored uploads of this account.
  Future<List<AttachmentQueueData>> uploads() =>
      _database.attachmentQueueDao.getAll();

  Future<void> save(String scope, String chatId, String content) {
    final updatedAt = _stamp();
    return _queue(
      () => _database.composerDraftsDao.saveDraft(
        scope: scope,
        chatId: chatId,
        content: content,
        updatedAt: updatedAt,
      ),
    );
  }

  /// Native session remaps have no server outbox. Serialize their draft move
  /// with this input's edits, using the exact app-owned remap proof at the UI.
  Future<void> remap(String scope, String from, String to) => _queue(
    () => _database.transaction(
      () => _database.composerDraftsDao.remapDraft(scope, from, to),
    ),
  );

  /// Moves the new chats' drafts whose scope is one [where] takes, and their
  /// recordings, to scope [to]: plain texts, the newest first, below what is
  /// there. All in one write, which [atWrite] is asked in last: when that
  /// throws, or anything fails, nothing has moved.
  Future<void> bring({
    required bool Function(String scope) where,
    required String to,
    required void Function() atWrite,
  }) => _queue(
    () => _database.transaction(() async {
      final drafts = _database.composerDraftsDao;
      final moving = await drafts.newChatsWhere(where);
      if (moving.scopes.isEmpty) return;
      final there = await drafts.readDraft(to, '');
      if (moving.drafts.isNotEmpty) {
        await drafts.saveDraft(
          scope: to,
          chatId: '',
          content: [
            ?there?.content,
            for (final draft in moving.drafts) draft.content,
          ].join('\n\n'),
          updatedAt: _stamp(),
        );
      }
      await _database.composerRecordingsDao.moveNewChats(moving.scopes, to);
      for (final scope in moving.scopes) {
        await _database.composerItemsDao.move(scope, '', to, '');
        await drafts.deleteDraft(scope, '');
      }
      atWrite();
    }),
  );

  Future<void> _queue(Future<void> Function() operation) {
    return _database.trackComposerDraftWrite(() => _inTurn(operation));
  }

  Future<void> _inTurn(Future<void> Function() operation) {
    final write = _after(_pending, operation);
    // Later edits still run if an earlier disk write failed.
    _pending = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return write;
  }

  Future<void> _after(
    Future<void>? earlier,
    Future<void> Function() operation,
  ) async {
    await earlier;
    await _goneCleared;
    await operation();
  }

  /// A send may finish after its editor is unmounted or a new editor opens.
  /// Only retire the exact snapshot that the committed turn admitted; the
  /// draft it covered is the draft again, unless its chat was deleted. Another
  /// box may have put words over it since: those stay.
  Future<void> clearIfUnchanged(String scope, String chatId, String content) =>
      _queue(
        () => _database.transaction(() async {
          final row = await _database.composerDraftsDao.readDraft(
            scope,
            chatId,
          );
          if (row == null) return;
          final rest = takeDraftOut(row.content, content);
          if (rest == null) return;
          Future<void> leave(String left) =>
              _database.composerDraftsDao.saveDraft(
                scope: scope,
                chatId: chatId,
                content: left,
                updatedAt: row.updatedAt,
              );
          try {
            await leave(rest);
          } on StateError {
            await leave('');
          }
        }),
      );

  Future<void> flush() async => _pending;
}
