import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';

import '../../../database/app_database.dart';

/// What went wrong with a saved recording: its capture was cut short, or
/// it was not turned into text, as the server takes files at its https address
/// only or for another reason.
enum ComposerRecordingFailure { capture, transcription, needsHttps }

/// A recording's failure, and when it was noted: a larger [noted] is newer.
typedef ComposerRecordingFailureNote = ({
  ComposerRecordingFailure kind,
  int noted,
});

/// Audio stays in the owning account's local database. No file paths, chat
/// titles, or audio bytes are included in sync or server chat payloads.
///
/// What went wrong with each recording is kept in memory only, beside it,
/// for every UI to show: a relaunch forgets it, and the recording stays.
class ComposerRecordingStore {
  ComposerRecordingStore(this._database);

  final AppDatabase _database;

  /// Done once the draft store has moved what it is about to: a read waits for it.
  Future<void> moving = Future<void>.value();
  final _failures = <String, ComposerRecordingFailureNote>{};
  final _failureChanges = StreamController<void>.broadcast(sync: true);
  var _noted = 0;

  /// Recordings discarded here. A failure noted for one afterwards (a
  /// transcription that read it before the discard and failed after) is
  /// dropped. Ids are never reused, and the set goes with the store.
  final _discarded = <String>{};

  ComposerRecordingFailure? failureOf(String id) => _failures[id]?.kind;

  /// Recording [id]'s failure and when it was noted, or null.
  ComposerRecordingFailureNote? noteOf(String id) => _failures[id];

  /// The `noted` of the newest failure noted for any draft: a failure noted
  /// later has a larger one.
  int get lastNoted => _noted;

  /// Notes [kind] for recording [id] as its newest failure, even when it is
  /// the kind it already had.
  void noteFailure(String id, ComposerRecordingFailure kind) {
    if (_discarded.contains(id)) return;
    _failures.remove(id);
    _failures[id] = (kind: kind, noted: ++_noted);
    _failureChanges.add(null);
  }

  /// Forgets recording [id]'s failure; with [noted], only that one.
  void clearFailure(String id, {int? noted}) {
    if (noted != null && _failures[id]?.noted != noted) return;
    if (_failures.remove(id) != null) _failureChanges.add(null);
  }

  /// The failures of draft [scope]/[chatId]'s recordings, oldest noted
  /// first: once its recordings are read, then on each change. Which
  /// recordings are the draft's is the database's answer, so a chat that
  /// gets its server id keeps its recordings' failures.
  Stream<Map<String, ComposerRecordingFailureNote>> watchFailures(
    String scope,
    String chatId,
  ) {
    Set<String>? ids;
    StreamSubscription<List<ComposerRecording>>? rows;
    StreamSubscription<void>? changes;
    late final StreamController<Map<String, ComposerRecordingFailureNote>> out;
    void emit() {
      final known = ids;
      if (known == null) return;
      out.add({
        for (final MapEntry(:key, :value) in _failures.entries)
          if (known.contains(key)) key: value,
      });
    }

    out = StreamController<Map<String, ComposerRecordingFailureNote>>(
      onListen: () {
        rows = watch(scope, chatId).listen((list) {
          ids = {for (final row in list) row.id};
          emit();
        }, onError: out.addError);
        changes = _failureChanges.stream.listen((_) => emit());
      },
      onCancel: () async {
        await rows?.cancel();
        await changes?.cancel();
      },
    );
    return out.stream;
  }

  /// Every recording stored for draft [scope]/[chatId], empty ones included.
  Stream<List<ComposerRecording>> watch(String scope, String chatId) async* {
    await moving;
    yield* _database.composerRecordingsDao.watch(scope, chatId);
  }

  /// The recordings draft [scope]/[chatId] holds at the time of the call: one
  /// begun later is left out, even when it is saved before this answers, and
  /// so is one not begun [after] a time.
  Future<List<String>> savedIds(
    String scope,
    String chatId, {
    DateTime? after,
  }) => _database.composerRecordingsDao.savedIds(
    scope,
    chatId,
    after: after?.millisecondsSinceEpoch,
  );

  /// The recordings the app's message box lists: those that hold audio. One
  /// is stored before the microphone is asked for, and holds nothing until it
  /// is heard.
  Stream<List<ComposerRecording>> watchListed(String scope, String chatId) =>
      watch(scope, chatId).map(
        (rows) => [
          for (final row in rows)
            if (row.byteCount > 0) row,
        ],
      );

  /// Whether [watchListed] has any now.
  Future<bool> listsAny(String scope, String chatId) async =>
      (await _database.composerRecordingsDao.savedIds(
        scope,
        chatId,
        heard: true,
      )).isNotEmpty;

  Future<ComposerRecordingWriter> begin({
    required String id,
    required String scope,
    required String chatId,
    required void Function() onFailure,
  }) async {
    await _database.trackComposerDraftWrite(
      () => _database.composerRecordingsDao.create(
        id: id,
        scope: scope,
        chatId: chatId,
        createdAt: clock.now().millisecondsSinceEpoch,
      ),
    );
    return ComposerRecordingWriter(
      (pcm) => _database.trackComposerDraftWrite(
        () => _database.composerRecordingsDao.append(id, pcm),
      ),
      onFailure: onFailure,
    );
  }

  Future<Uint8List> readPcm(String id) =>
      _database.composerRecordingsDao.readPcm(id);

  Future<Uint8List> readWav(String id) async => pcm16Wav(await readPcm(id));

  Future<void> discard(String id) async {
    await _database.trackComposerDraftWrite(
      () => _database.composerRecordingsDao.discard(id),
    );
    _discarded.add(id);
    clearFailure(id);
  }
}

/// Buffers at most one second during healthy capture. A flush commits each
/// chunk transactionally; an interrupted process can restore every commit.
/// Failed writes retain their bytes in memory for an explicit retry.
class ComposerRecordingWriter {
  ComposerRecordingWriter(this._append, {required this.onFailure}) {
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(flush().catchError((Object _) {}));
    });
  }

  /// Stores audio and returns how many bytes of it were kept.
  final Future<int> Function(Uint8List) _append;
  final void Function() onFailure;
  final _pending = <Uint8List>[];
  Future<void> _tail = Future<void>.value();
  Timer? _timer;
  bool _closed = false;
  bool _failed = false;
  int _savedBytes = 0;
  int get savedBytes => _savedBytes;

  /// Whether audio is still only in memory.
  bool get hasUnsaved => _pending.isNotEmpty;

  void add(Uint8List pcm) {
    if (_closed || pcm.isEmpty) return;
    _pending.add(Uint8List.fromList(pcm));
  }

  Future<void> flush() {
    final write = _tail.then((_) async {
      if (_pending.isEmpty) return;
      final count = _pending.length;
      final bytes = BytesBuilder(copy: false);
      for (final chunk in _pending.take(count)) {
        bytes.add(chunk);
      }
      try {
        final kept = await _append(bytes.takeBytes());
        _savedBytes += kept;
        _pending.removeRange(0, count);
        _failed = false;
      } catch (_) {
        if (!_failed) onFailure();
        _failed = true;
        rethrow;
      }
    });
    _tail = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return write;
  }

  Future<void> close() {
    if (!_closed) {
      // No timer tries again after this write, and the notice of an earlier
      // failure, with its Retry, may be gone: this one is said anew.
      _tail = _tail.then((_) => _failed = false);
    }
    _closed = true;
    _timer?.cancel();
    _timer = null;
    return flush();
  }
}

/// Mono 16-bit little-endian PCM at 16 kHz, shared by capture and retry.
Uint8List pcm16Wav(Uint8List pcm) {
  if (pcm.length.isOdd) throw ArgumentError('Incomplete PCM sample');
  final wav = Uint8List(44 + pcm.length);
  final header = ByteData.sublistView(wav);
  void text(int offset, String value) =>
      wav.setRange(offset, offset + 4, ascii.encode(value));
  text(0, 'RIFF');
  header.setUint32(4, 36 + pcm.length, Endian.little);
  text(8, 'WAVE');
  text(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  text(36, 'data');
  header.setUint32(40, pcm.length, Endian.little);
  wav.setRange(44, wav.length, pcm);
  return wav;
}

/// The samples of [wav], which must be 16 kHz mono 16-bit PCM ([pcm16Wav]'s
/// format): what the device's recognizer takes. A [FormatException] for
/// anything else.
Uint8List pcmOfWav(Uint8List wav) {
  String tag(int at) => String.fromCharCodes(wav, at, at + 4);
  if (wav.length < 12 || tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw const FormatException('not a WAV file');
  }
  final header = ByteData.sublistView(wav);
  var format = false;
  var at = 12;
  while (at + 8 <= wav.length) {
    final size = header.getUint32(at + 4, Endian.little);
    final body = at + 8;
    if (body + size > wav.length) {
      throw const FormatException('a WAV chunk runs past the end');
    }
    switch (tag(at)) {
      case 'fmt ':
        format =
            size >= 16 &&
            header.getUint16(body, Endian.little) == 1 &&
            header.getUint16(body + 2, Endian.little) == 1 &&
            header.getUint32(body + 4, Endian.little) == 16000 &&
            header.getUint16(body + 14, Endian.little) == 16;
        if (!format) {
          throw const FormatException('not 16 kHz mono 16-bit PCM');
        }
      case 'data' when format:
        if (size.isOdd) throw const FormatException('incomplete samples');
        return Uint8List.sublistView(wav, body, body + size);
    }
    at = body + size + size % 2;
  }
  throw const FormatException('no PCM data in the WAV file');
}
