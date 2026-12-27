import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';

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

/// One draft of both, [below] on a new line under [above]; one that can't be
/// read is left out.
String? joinDrafts(String? above, String? below) {
  Map<String, dynamic>? read(String? stored) =>
      switch (_draftMap(stored ?? '')) {
        {'v': 1, 'text': final String text} && final draft
            when text.isNotEmpty =>
          draft,
        _ => null,
      };
  final (first, second) = (read(above), read(below));
  if (first == null) return second == null ? null : below;
  if (second == null) return above;
  final shift = '${first['text']}'.length + 1;
  return jsonEncode({
    ...first,
    'text': '${first['text']}\n${second['text']}',
    'mentions': [
      ...?first['mentions'] as List?,
      for (final mention in second['mentions'] as List? ?? const [])
        if (mention case {'start': final int start, 'end': final int end})
          {...mention, 'start': start + shift, 'end': end + shift},
    ],
  });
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
  ComposerDraftStore(this._database);

  final AppDatabase _database;
  late final recordings = ComposerRecordingStore(_database);
  Future<void> _pending = Future<void>.value();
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

  /// Moves the new chats' drafts of [from] whose scope is one [where] takes, and
  /// their recordings, to scope [to] here: plain texts, the newest first, below
  /// what is there. [atWrite] is asked last: when it throws, nothing has moved.
  ///
  /// Out of another database they are gone only once they are kept here. When
  /// that fails it is tried again the next time, and what is marked here as
  /// brought isn't added again, whatever has become of it since.
  Future<void> bring(
    ComposerDraftStore from, {
    required bool Function(String scope) where,
    required String to,
    required void Function() atWrite,
  }) => _queue(() async {
    final kept = from._database;
    final sameDatabase = identical(kept, _database);
    if (!identical(from, this)) await from._pending;
    final moving = await kept.composerDraftsDao.newChatsWhere(where);
    if (moving.scopes.isEmpty) return;
    Future<void> leave() => kept.transaction(() async {
      for (final scope in moving.scopes) {
        await kept.composerDraftsDao.deleteDraft(scope, '');
      }
    });
    await _database.transaction(() async {
      final there = await _database.composerDraftsDao.readDraft(to, '');
      var text = there?.content ?? '';
      for (final draft in await _notBrought(moving.drafts)) {
        text = text.isEmpty ? draft.content : '$text\n\n${draft.content}';
        if (!sameDatabase) {
          await _database.syncMetaDao.setValue(_broughtKey(draft), '1');
        }
      }
      if (text.isNotEmpty && text != there?.content) {
        await _database.composerDraftsDao.saveDraft(
          scope: to,
          chatId: '',
          content: text,
          updatedAt: _stamp(),
        );
      }
      await _database.composerRecordingsDao.bring(
        kept.composerRecordingsDao,
        scopes: moving.scopes,
        to: to,
      );
      if (sameDatabase) await leave();
      atWrite();
    });
    if (sameDatabase) return;
    try {
      await leave();
    } on Object catch (error) {
      DebugLogger.warning(
        'brought-drafts-not-cleared',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  });

  /// A draft as it was brought here: changed since, it is another one.
  static String _broughtKey(ComposerDraft draft) =>
      'draft_brought:${draft.scope}:${draft.updatedAt}';

  Future<List<ComposerDraft>> _notBrought(List<ComposerDraft> drafts) async => [
    for (final draft in drafts)
      if (await _database.syncMetaDao.getValue(_broughtKey(draft)) == null)
        draft,
  ];

  /// The scope of the newest draft in [from] that [bring] has yet to move to
  /// [to], where there is none; null when there is one, or nothing to move.
  Future<String?> scopeToBring(
    ComposerDraftStore from, {
    required bool Function(String scope) where,
    required String to,
  }) async {
    if (await read(to, '') != null) return null;
    await from._pending;
    final moving = await from._database.composerDraftsDao.newChatsWhere(where);
    return (await _notBrought(moving.drafts)).firstOrNull?.scope;
  }

  Future<void> _queue(Future<void> Function() operation) {
    return _database.trackComposerDraftWrite(() {
      final write = _pending.then((_) => operation());
      // Later edits still run if an earlier disk write failed.
      _pending = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      return write;
    });
  }

  /// A send may finish after its editor is unmounted or a new editor opens.
  /// Only retire the exact snapshot that the committed turn admitted; the
  /// draft it covered is the draft again, unless its chat was deleted.
  Future<void> clearIfUnchanged(String scope, String chatId, String content) =>
      _queue(
        () => _database.transaction(() async {
          final row = await _database.composerDraftsDao.readDraft(
            scope,
            chatId,
          );
          if (row == null) return;
          final (:shown, :covered) = uncoverDraft(row.content);
          if (shown != content) return;
          Future<void> leave(String left) =>
              _database.composerDraftsDao.saveDraft(
                scope: scope,
                chatId: chatId,
                content: left,
                updatedAt: row.updatedAt,
              );
          try {
            await leave(covered?.draft ?? '');
          } on StateError {
            await leave('');
          }
        }),
      );

  Future<void> flush() => _pending;
}
