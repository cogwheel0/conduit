import 'dart:convert';
import 'dart:math' as math;

import '../../../database/app_database.dart';
import 'composer_recording_store.dart';

/// The draft [shown], as it is stored while it covers another one: a text the
/// app put in keeps the draft that was there, until it is sent or emptied.
String coverDraft(String shown, String? covered) {
  if (covered == null) return shown;
  if (shown.isEmpty) return covered;
  final (draft, below) = (_draftMap(shown), _draftMap(covered));
  if (draft == null || below == null) return shown;
  return jsonEncode({...draft, 'covered': below});
}

/// What [coverDraft] joined; nothing covered when that can't be read, as it is
/// the whole draft once the text over it is gone.
({String shown, String? covered}) uncoverDraft(String stored) {
  final draft = _draftMap(stored);
  if (draft == null || !draft.containsKey('covered')) {
    return (shown: stored, covered: null);
  }
  final covered = draft.remove('covered');
  return (
    shown: jsonEncode(draft),
    covered: switch (covered) {
      {'v': 1, 'text': final String text} when text.isNotEmpty => jsonEncode(
        covered,
      ),
      _ => null,
    },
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
            await leave(covered ?? '');
          } on StateError {
            await leave('');
          }
        }),
      );

  Future<void> flush() => _pending;
}
