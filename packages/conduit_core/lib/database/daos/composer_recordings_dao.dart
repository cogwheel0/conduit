import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/composer_recordings.dart';

part 'composer_recordings_dao.g.dart';

@DriftAccessor(tables: [ComposerRecordings, ComposerRecordingChunks])
class ComposerRecordingsDao extends DatabaseAccessor<AppDatabase>
    with _$ComposerRecordingsDaoMixin, LastingWatches {
  ComposerRecordingsDao(super.db);

  Future<String> _resolve(String scope, String chatId) =>
      attachedDatabase.composerDraftsDao.resolveChatId(scope, chatId);

  /// The most audio one recording keeps: ten minutes, which is also how long
  /// a dictation listens.
  static const int _maxBytes = 16000 * 2 * 600;

  Future<void> create({
    required String id,
    required String scope,
    required String chatId,
    required int createdAt,
  }) => attachedDatabase.transaction(() async {
    final resolved = await _resolve(scope, chatId);
    if (await attachedDatabase.composerDraftsDao.chatGone(scope, resolved)) {
      throw StateError('The chat is no longer available for recording');
    }
    await into(composerRecordings).insert(
      ComposerRecordingsCompanion.insert(
        id: id,
        scope: scope,
        chatId: resolved,
        createdAt: createdAt,
      ),
    );
  });

  Stream<List<ComposerRecording>> watch(String scope, String chatId) =>
      lastingWatch(() => _watch(scope, chatId));

  Stream<List<ComposerRecording>> _watch(String scope, String chatId) async* {
    final resolved = await _resolve(scope, chatId);
    yield* (select(composerRecordings)
          ..where((r) => r.scope.equals(scope) & r.chatId.equals(resolved))
          ..orderBy([(r) => OrderingTerm.asc(r.createdAt)]))
        .watch();
  }

  /// One transaction, because those run in the order they were asked for:
  /// a [create] called after this one is not in the answer.
  ///
  /// With [heard], only those that hold audio.
  Future<List<String>> savedIds(
    String scope,
    String chatId, {
    int? after,
    bool heard = false,
  }) =>
      attachedDatabase.transaction(() async {
        final resolved = await _resolve(scope, chatId);
        final rows =
            await (select(composerRecordings)..where(
                  (r) =>
                      r.scope.equals(scope) &
                      r.chatId.equals(resolved) &
                      (after == null
                          ? const Constant(true)
                          : r.createdAt.isBiggerThanValue(after)) &
                      (heard
                          ? r.byteCount.isBiggerThanValue(0)
                          : const Constant(true)),
                ))
                .get();
        return [for (final row in rows) row.id];
      });

  /// Adds [pcm] to recording [id], or as much of it as fits, and returns how
  /// many bytes were kept. An error is worth trying again: audio that can never
  /// be kept is dropped instead, so that a recording can always be closed.
  Future<int> append(String id, Uint8List pcm) =>
      attachedDatabase.transaction(() async {
        if (pcm.isEmpty || pcm.length.isOdd) {
          throw ArgumentError('PCM must contain complete 16-bit samples');
        }
        final row = await (select(
          composerRecordings,
        )..where((r) => r.id.equals(id))).getSingleOrNull();
        // Discard or chat deletion wins over an already queued capture chunk.
        if (row == null ||
            await attachedDatabase.composerDraftsDao.chatGone(
              row.scope,
              row.chatId,
            )) {
          return 0;
        }
        final kept = math.min(pcm.length, _maxBytes - row.byteCount);
        if (kept <= 0) return 0;
        await into(composerRecordingChunks).insert(
          ComposerRecordingChunksCompanion.insert(
            recordingId: id,
            sequence: row.byteCount,
            pcm: Uint8List.sublistView(pcm, 0, kept),
          ),
        );
        await (update(composerRecordings)..where((r) => r.id.equals(id))).write(
          ComposerRecordingsCompanion(
            byteCount: Value(row.byteCount + kept),
          ),
        );
        return kept;
      });

  Future<Uint8List> readPcm(String id) async {
    final chunks =
        await (select(composerRecordingChunks)
              ..where((r) => r.recordingId.equals(id))
              ..orderBy([(r) => OrderingTerm.asc(r.sequence)]))
            .get();
    final bytes = BytesBuilder(copy: false);
    for (final chunk in chunks) {
      bytes.add(chunk.pcm);
    }
    return bytes.takeBytes();
  }

  Future<void> discard(String id) async {
    await (delete(composerRecordings)..where((r) => r.id.equals(id))).go();
  }

  Future<void> discardChat(String scope, String chatId) async {
    final resolved = await _resolve(scope, chatId);
    await (delete(
      composerRecordings,
    )..where((r) => r.scope.equals(scope) & r.chatId.equals(resolved))).go();
  }

  /// The scopes of the new chats that have recordings.
  Future<List<String>> newChatScopes() =>
      (selectOnly(composerRecordings, distinct: true)
            ..addColumns([composerRecordings.scope])
            ..where(composerRecordings.chatId.equals('')))
          .map((row) => row.read(composerRecordings.scope)!)
          .get();

  /// Puts the new chats' recordings of [scopes] into scope [to].
  Future<void> moveNewChats(Set<String> scopes, String to) async {
    await (update(composerRecordings)
          ..where((r) => r.chatId.equals('') & r.scope.isIn(scopes)))
        .write(ComposerRecordingsCompanion(scope: Value(to)));
  }

  Future<void> moveChat(String scope, String chatId, String toScope) async {
    await (update(composerRecordings)
          ..where((r) => r.scope.equals(scope) & r.chatId.equals(chatId)))
        .write(ComposerRecordingsCompanion(scope: Value(toScope)));
  }

  Future<void> remap(String scope, String from, String to) async {
    await (update(composerRecordings)
          ..where((r) => r.scope.equals(scope) & r.chatId.equals(from)))
        .write(ComposerRecordingsCompanion(chatId: Value(to)));
  }
}
