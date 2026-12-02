import 'dart:math' as math;

import '../../../database/app_database.dart';
import 'composer_recording_store.dart';

/// Serializes input writes so a slow older edit cannot replace a newer one.
/// The DAO is captured from the owning account's database, never resolved
/// again after an asynchronous boundary.
class ComposerDraftStore {
  ComposerDraftStore(this._database);

  final AppDatabase _database;
  late final recordings = ComposerRecordingStore(_database);
  Future<void> _pending = Future<void>.value();
  int _lastUpdatedAt = 0;

  /// The words the sync gave back that a read offered, by scope and chat,
  /// with the draft that read saw and the host's join, until a save that
  /// holds them takes them ([save]'s `takesRecovered`).
  final _offered =
      <
        String,
        ({
          String words,
          String? seen,
          String? Function(String? draft, String words) join,
          Object? writer,
        })
      >{};

  static String _key(String scope, String chatId) => '$scope\u0000$chatId';

  /// The words given back that [read] last offered for [chatId], if any.
  String? offeredRecovered(String scope, String chatId) =>
      _offered[_key(scope, chatId)]?.words;

  /// [chatId]'s draft. With [joinRecovered], the host's way of joining
  /// words the sync gave back to its draft form, those words are moved into
  /// it ([ComposerDraftsDao.readDraftOnOpen]); without, they stay apart.
  /// [writer]: the input reading, whose own later saves ([save]) are then
  /// not taken for a draft stored by another since this read.
  Future<String?> read(
    String scope,
    String chatId, {
    String? Function(String? draft, String words)? joinRecovered,
    Object? writer,
  }) async {
    await _pending;
    final drafts = _database.composerDraftsDao;
    if (joinRecovered == null) {
      return (await drafts.readDraft(scope, chatId))?.content;
    }
    final read = await drafts.readDraftOnOpen(
      scope,
      chatId,
      join: joinRecovered,
    );
    final key = _key(scope, chatId);
    if (read.recovered == null) {
      _offered.remove(key);
    } else {
      _offered[key] = (
        words: read.recovered!,
        seen: read.draft,
        join: joinRecovered,
        writer: writer,
      );
    }
    return read.content;
  }

  /// [current], a draft the composer already holds for [chatId] (an input
  /// reopened from its own copy), with the words the sync gave back that
  /// wait joined to it by [joinRecovered], and offered as [read] offers
  /// them; null when none wait or the join refuses (nothing is offered).
  Future<String?> joinRecoveredInto(
    String scope,
    String chatId,
    String current, {
    required String? Function(String? draft, String words) joinRecovered,
    Object? writer,
  }) async {
    await _pending;
    final key = _key(scope, chatId);
    final waiting = scope == 'chat'
        ? await _database.composerDraftsDao.readRecovered(chatId)
        : null;
    final words = waiting?.words;
    final joined = words == null ? null : joinRecovered(current, words);
    if (joined == null) {
      _offered.remove(key);
    } else {
      _offered[key] = (
        words: words!,
        seen: waiting!.draft,
        join: joinRecovered,
        writer: writer,
      );
    }
    return joined;
  }

  Future<String> resolveChatId(String scope, String chatId) =>
      _database.composerDraftsDao.resolveChatId(scope, chatId);

  /// [takesRecovered]: this save holds the words given back that [read]
  /// offered for the chat, which are then dropped with it; a draft stored
  /// since that read is kept, the words joined below it
  /// ([ComposerDraftsDao.saveDraft]). Answers with the text now stored.
  /// [writer]: the input saving, as its read named it.
  Future<String> save(
    String scope,
    String chatId,
    String content, {
    bool takesRecovered = false,
    Object? writer,
  }) {
    final key = _key(scope, chatId);
    final taken = takesRecovered ? _offered[key] : null;
    var stored = content;
    final updatedAt = math.max(
      DateTime.now().millisecondsSinceEpoch,
      _lastUpdatedAt + 1,
    );
    _lastUpdatedAt = updatedAt;
    return _queue(() async {
      stored = await _database.composerDraftsDao.saveDraft(
        scope: scope,
        chatId: chatId,
        content: content,
        updatedAt: updatedAt,
        takeRecovered: taken?.words,
        takenFrom: taken == null ? null : (draft: taken.seen),
        rejoin: taken?.join,
      );
    }).then((_) {
      // Taken once stored: a save that failed leaves the offer for the next.
      final offer = _offered[key];
      if (taken != null && identical(offer, taken)) {
        _offered.remove(key);
      } else if (taken == null &&
          writer != null &&
          offer != null &&
          identical(offer.writer, writer)) {
        // The reader's own draft is not one stored by another since.
        _offered[key] = (
          words: offer.words,
          seen: stored,
          join: offer.join,
          writer: writer,
        );
      }
      return stored;
    });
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
  /// Only retire the exact snapshot that the committed turn admitted.
  Future<void> clearIfUnchanged(String scope, String chatId, String content) =>
      _queue(
        () => _database.transaction(() async {
          final row = await _database.composerDraftsDao.readDraft(
            scope,
            chatId,
          );
          if (row?.content == content) {
            await _database.composerDraftsDao.saveDraft(
              scope: scope,
              chatId: chatId,
              content: '',
              updatedAt: 0,
            );
          }
        }),
      );

  Future<void> flush() => _pending;
}
