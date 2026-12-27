import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/composer_recordings.dart';

part 'composer_recordings_dao.g.dart';

@DriftAccessor(tables: [ComposerRecordings, ComposerRecordingChunks])
class ComposerRecordingsDao extends DatabaseAccessor<AppDatabase>
    with _$ComposerRecordingsDaoMixin {
  ComposerRecordingsDao(super.db);

  Future<String> _resolve(String scope, String chatId) =>
      attachedDatabase.composerDraftsDao.resolveChatId(scope, chatId);

  /// The most audio one recording keeps: ten minutes, which is also how long
  /// a dictation listens.
  static const int _maxBytes = 16000 * 2 * 600;

  Future<bool> _chatGone(String scope, String chatId) async {
    if (scope != 'chat') return false;
    final chat = await attachedDatabase.chatsDao.getChat(chatId);
    return chat == null || chat.deleted;
  }

  Future<void> create({
    required String id,
    required String scope,
    required String chatId,
    required int createdAt,
  }) => attachedDatabase.transaction(() async {
    final resolved = await _resolve(scope, chatId);
    if (await _chatGone(scope, resolved)) {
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

  Stream<List<ComposerRecording>> watch(String scope, String chatId) async* {
    final resolved = await _resolve(scope, chatId);
    yield* (select(composerRecordings)
          ..where((r) => r.scope.equals(scope) & r.chatId.equals(resolved))
          ..orderBy([(r) => OrderingTerm.asc(r.createdAt)]))
        .watch();
  }

  /// One transaction, because those run in the order they were asked for:
  /// a [create] called after this one is not in the answer.
  Future<List<String>> savedIds(String scope, String chatId, {int? after}) =>
      attachedDatabase.transaction(() async {
        final resolved = await _resolve(scope, chatId);
        final rows =
            await (select(composerRecordings)..where(
                  (r) =>
                      r.scope.equals(scope) &
                      r.chatId.equals(resolved) &
                      (after == null
                          ? const Constant(true)
                          : r.createdAt.isBiggerThanValue(after)),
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
        if (row == null || await _chatGone(row.scope, row.chatId)) return 0;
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

  /// Puts the new chats' recordings of [scopes] in [from] into scope [to] here.
  /// From another database they are copied, each one once: discarded here
  /// before it is gone from there, it doesn't come back.
  Future<void> bring(
    ComposerRecordingsDao from, {
    required Set<String> scopes,
    required String to,
  }) async {
    if (identical(from.attachedDatabase, attachedDatabase)) {
      await (update(composerRecordings)
            ..where((r) => r.chatId.equals('') & r.scope.isIn(scopes)))
          .write(ComposerRecordingsCompanion(scope: Value(to)));
      return;
    }
    final rows = await (from.select(from.composerRecordings)
          ..where((r) => r.chatId.equals('') & r.scope.isIn(scopes)))
        .get();
    for (final row in rows) {
      final brought = 'recording_brought:${row.id}';
      if (await attachedDatabase.syncMetaDao.getValue(brought) != null) continue;
      await attachedDatabase.syncMetaDao.setValue(brought, '1');
      await into(composerRecordings).insert(row.copyWith(scope: to));
      final chunks = await (from.select(from.composerRecordingChunks)
            ..where((r) => r.recordingId.equals(row.id)))
          .get();
      for (final chunk in chunks) {
        await into(composerRecordingChunks).insert(chunk);
      }
    }
  }

  Future<void> remap(String scope, String from, String to) async {
    await (update(composerRecordings)
          ..where((r) => r.scope.equals(scope) & r.chatId.equals(from)))
        .write(ComposerRecordingsCompanion(chatId: Value(to)));
  }
}
