import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:uuid/uuid.dart';

import 'dictation_service.dart';
import 'drafts_service.dart';
import 'https_only_args.dart';

/// `recordings.*` and `GET /recordings/{id}`: a dictation's audio, kept with
/// the unsent draft as the phone keeps it (core's [ComposerRecordingStore]).
///
/// The window sends the audio as it records, a second at a time; each
/// `recordings.append` answers once its audio is committed, so a crash of
/// the window or of this daemon loses at most the second in flight. The
/// draft's recordings are listed beside the composer until it is sent
/// (then the window discards them) or until each is discarded.
///
/// A temporary or read-only chat keeps no draft, and so no recordings: the
/// window then keeps the audio itself for as long as it transcribes it.
final class RecordingsService {
  RecordingsService({
    required DraftsService drafts,
    required DictationService dictation,
    ComposerDraftContext Function()? appDraft,
  }) : _drafts = drafts,
       _dictation = dictation,
       _appDraft = appDraft;

  final DraftsService _drafts;

  /// The draft of the chat the app's own interface has open, as its
  /// composer has it (`openChat`); null on a host with none.
  final ComposerDraftContext Function()? _appDraft;
  final DictationService _dictation;
  final Map<String, _Open> _open = <String, _Open>{};
  final Set<Future<RecordingStarted>> _starting = <Future<RecordingStarted>>{};
  bool _closed = false;

  /// Where the recordings of [chatId]'s draft (a new chat's in [folderId])
  /// live; with [openChat], of the app's open chat, which [chatId] names as
  /// the caller sees it (null: its new chat), as `queue.add` and
  /// `chatSettings.*` take `openChat`.
  Future<ComposerDraftContext> _contextOf(
    String? chatId,
    String? folderId, {
    required bool openChat,
  }) async {
    if (!openChat) return _drafts.contextFor(chatId, folderId);
    final app =
        _appDraft ??
        (throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'this host shows no chat of its own',
        ));
    if (folderId != null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: "the app knows its open chat's folder",
      );
    }
    final draft = app();
    if ((draft.chatId.isEmpty ? null : draft.chatId) != chatId) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'closed'},
        debugMessage: 'the app has another chat open',
      );
    }
    return draft;
  }

  /// 16 kHz mono 16-bit: 32 bytes a millisecond.
  static int durationMs(int byteCount) => byteCount ~/ 32;

  Future<RecordingList> list(RecordingTarget target) async {
    final context = await _contextOf(
      target.chatId,
      target.folderId,
      openChat: target.openChat,
    );
    final store = context.store;
    if (store == null) return const RecordingList(stored: false);
    return RecordingList(
      recordings: await _rows(store, context, openChat: target.openChat),
    );
  }

  /// The draft's recordings; of the app's own open chat ([openChat]), those
  /// its message box lists.
  Future<List<RecordingDto>> _rows(
    ComposerDraftStore store,
    ComposerDraftContext context, {
    bool openChat = false,
  }) async {
    final stored = store.recordings;
    final rows =
        await (openChat
                ? stored.watchListed(context.scope, context.chatId)
                : stored.watch(context.scope, context.chatId))
            .first;
    return <RecordingDto>[
      for (final ComposerRecording row in rows)
        RecordingDto(
          id: row.id,
          createdAt: row.createdAt,
          byteCount: row.byteCount,
          durationMs: durationMs(row.byteCount),
          failure: switch (store.recordings.noteOf(row.id)?.kind) {
            null => null,
            ComposerRecordingFailure.capture => RecordingFailure.capture,
            ComposerRecordingFailure.transcription ||
            ComposerRecordingFailure.needsHttps =>
              RecordingFailure.transcription,
          },
          failureNoted: store.recordings.noteOf(row.id)?.noted,
          failureNeedsHttps:
              store.recordings.noteOf(row.id)?.kind ==
              ComposerRecordingFailure.needsHttps,
        ),
    ];
  }

  /// Starts a recording for [target]'s draft, owned by window [sessionId]
  /// (its recordings close when it goes).
  Future<RecordingStarted> begin(
    RecordingTarget target, {
    required String sessionId,
  }) {
    final starting = _begin(target, sessionId: sessionId);
    _starting.add(starting);
    return starting.whenComplete(() => _starting.remove(starting));
  }

  Future<RecordingStarted> _begin(
    RecordingTarget target, {
    required String sessionId,
  }) async {
    final context = await _contextOf(
      target.chatId,
      target.folderId,
      openChat: target.openChat,
    );
    final store = context.store;
    if (store == null) return const RecordingStarted(stored: false);
    final id = const Uuid().v4();
    final ComposerRecordingWriter writer;
    try {
      writer = await store.recordings.begin(
        id: id,
        scope: context.scope,
        chatId: context.chatId,
        // `append` reports a failed write itself.
        onFailure: () {},
      );
    } on StateError {
      // The chat was deleted meanwhile: nothing to keep it under.
      return const RecordingStarted(stored: false);
    }
    final open = _Open(store.recordings, writer, sessionId);
    if (_closed) {
      // Everything closed while this one started: nobody will close it.
      await _close(id, open);
      throw const RpcError(
        code: ConduitErrorCodes.daemonUnavailable,
        debugMessage: 'the recordings are closed',
      );
    }
    _open[id] = open;
    return RecordingStarted(id: id);
  }

  /// Commits [chunk]'s audio, and any a failed write held back: an empty
  /// chunk just tries those again.
  Future<RecordingSaved> append(RecordingChunk chunk) async {
    final open = _open[chunk.id] ?? (throw _notOpen(chunk.id));
    final Uint8List pcm;
    try {
      pcm = base64Decode(chunk.pcm);
    } on FormatException {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'the audio is not base64',
      );
    }
    if (pcm.length.isOdd) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'incomplete 16-bit samples',
      );
    }
    open.writer.add(pcm);
    try {
      await open.writer.flush();
    } on Object catch (error) {
      DebugLogger.warning(
        'recording-write-failed',
        scope: 'daemon/recordings',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the recording could not be saved: $error',
        retryable: true,
      );
    }
    return RecordingSaved(id: chunk.id, savedBytes: open.writer.savedBytes);
  }

  /// Ends recording [ref]; one with nothing in it is not kept.
  Future<RecordingSaved> close(RecordingRef ref) async {
    final open = _open.remove(ref.id) ?? (throw _notOpen(ref.id));
    return _close(ref.id, open);
  }

  Future<RecordingSaved> _close(String id, _Open open) async {
    try {
      await open.writer.close();
    } on Object {
      // What was committed stays; the rest is lost with the window.
    }
    if (open.writer.savedBytes == 0) {
      await open.store.discard(id);
      return RecordingSaved(id: id, discarded: true);
    }
    return RecordingSaved(id: id, savedBytes: open.writer.savedBytes);
  }

  /// Closes what window [sessionId] left recording: it crashed or quit, and
  /// what it sent is kept for its next launch.
  Future<void> closeOwnedBy(String sessionId) async {
    final ids = <String>[
      for (final MapEntry(:key, :value) in _open.entries)
        if (value.sessionId == sessionId) key,
    ];
    for (final id in ids) {
      final open = _open.remove(id);
      if (open != null) await _close(id, open);
    }
  }

  /// Closes what every window left recording, as each window's closing
  /// would ([closeOwnedBy]): the services are going first.
  Future<void> closeAll() async {
    _closed = true;
    // One still starting closes itself once it has started ([begin]).
    await Future.wait(_starting.toList())
        .then<void>((_) {}, onError: (Object _) {});
    for (final id in _open.keys.toList()) {
      final open = _open.remove(id);
      if (open != null) await _close(id, open);
    }
  }

  Future<RecordingList> discard(RecordingRef ref) async {
    final context = await _contextOf(
      ref.chatId,
      ref.folderId,
      openChat: ref.openChat,
    );
    final store = context.store;
    if (store == null) return const RecordingList(stored: false);
    final open = _open.remove(ref.id);
    if (open != null) {
      try {
        await open.writer.close();
      } on Object {
        // Discarded either way.
      }
    }
    await store.recordings.discard(ref.id);
    return RecordingList(
      recordings: await _rows(store, context, openChat: ref.openChat),
    );
  }

  /// Recording [ref] as 16 kHz mono WAV.
  Future<Uint8List> wav(RecordingRef ref) async => (await _wav(
    ref.id,
    await _contextOf(ref.chatId, ref.folderId, openChat: ref.openChat),
  )).wav;

  Future<({Uint8List wav, ComposerDraftStore store})> _wav(
    String id,
    ComposerDraftContext context,
  ) async {
    final store = context.store;
    if (store == null) throw _missing(id);
    // Only what this draft holds: an id from another draft reads nothing.
    final known = await _rows(store, context);
    if (!known.any((r) => r.id == id)) throw _missing(id);
    final pcm = await store.recordings.readPcm(id);
    if (pcm.isEmpty) throw _missing(id);
    return (wav: pcm16Wav(pcm), store: store);
  }

  /// Recording [request] as text. A failure is noted beside the recording,
  /// for every window to show, until it is transcribed or goes.
  Future<VoiceTranscript> transcribe(RecordingTranscribe request) async {
    // The account it was asked under: its audio goes to no other's backend.
    final session = _dictation.session();
    // And its chat's model, before the app can have another chat open.
    final model =
        request.modelId ?? (request.openChat ? _dictation.openChatModel : null);
    final context = await _contextOf(
      request.chatId,
      request.folderId,
      openChat: request.openChat,
    );
    final (:wav, :store) = await _wav(request.id, context);
    try {
      final transcript = await _dictation.transcribe(
        wav,
        contentType: 'audio/wav',
        engine: request.engine,
        modelId: model,
        chatId: request.chatId,
        session: session,
      );
      if (transcript.text.trim().isEmpty) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no speech was heard in it',
        );
      }
      store.recordings.clearFailure(request.id);
      return transcript;
    } on Object catch (error) {
      // Dropped by the store when the recording was discarded meanwhile.
      store.recordings.noteFailure(
        request.id,
        saysHttpsOnly(error)
            ? ComposerRecordingFailure.needsHttps
            : ComposerRecordingFailure.transcription,
      );
      rethrow;
    }
  }

  /// Recording [ref] was transcribed elsewhere: the failure it names is over.
  Future<RecordingList> clearFailure(RecordingFailureRef ref) async {
    final context = await _contextOf(
      ref.chatId,
      ref.folderId,
      openChat: ref.openChat,
    );
    final store = context.store;
    if (store == null) return const RecordingList(stored: false);
    // Only what this draft holds, as in [_wav].
    final known = await _rows(store, context);
    if (known.any((r) => r.id == ref.id)) {
      store.recordings.clearFailure(ref.id, noted: ref.noted);
    }
    return RecordingList(
      recordings: await _rows(store, context, openChat: ref.openChat),
    );
  }

  static RpcError _notOpen(String id) => RpcError(
    code: ConduitErrorCodes.notFound,
    args: <String, String>{'id': id},
    debugMessage: 'no recording is open with that id',
  );

  static RpcError _missing(String id) => RpcError(
    code: ConduitErrorCodes.notFound,
    args: <String, String>{'id': id},
    debugMessage: 'no such recording',
  );
}

final class _Open {
  _Open(this.store, this.writer, this.sessionId);

  final ComposerRecordingStore store;
  final ComposerRecordingWriter writer;
  final String sessionId;
}
