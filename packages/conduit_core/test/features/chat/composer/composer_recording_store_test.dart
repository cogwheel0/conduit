import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;
  late ComposerRecordingStore store;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    store = ComposerRecordingStore(db);
  });

  tearDown(() => db.close());

  Future<void> record(String id, String chatId) async {
    final writer = await store.begin(
      id: id,
      scope: 'chat',
      chatId: chatId,
      onFailure: () => fail('save failed'),
    );
    writer.add(Uint8List.fromList([1, 0, 2, 0]));
    await writer.close();
  }

  test('a last write that fails is said again, and can still be retried',
      () async {
    var fails = true;
    var said = 0;
    final writer = ComposerRecordingWriter((pcm) async {
      if (fails) throw StateError('Synthetic disk failure');
      return pcm.length;
    }, onFailure: () => said++)..add(Uint8List.fromList([1, 0]));
    await check(writer.flush()).throws<StateError>();
    await check(writer.flush()).throws<StateError>();
    check(said).equals(1);

    await check(writer.close()).throws<StateError>();
    check(said).equals(2);
    // Stopping dictation closes it a second time.
    await check(writer.close()).throws<StateError>();
    check(said).equals(2);
    fails = false;
    await writer.flush();
    check(writer.savedBytes).equals(2);
  });

  // Dictation starts no recording before the last one is closed.
  test('a recording past ten minutes keeps the first ten and closes', () async {
    const limit = 16000 * 2 * 600;
    final writer = await store.begin(
      id: 'long',
      scope: 'new:',
      chatId: '',
      onFailure: () => fail('ten minutes are saved'),
    );
    writer.add(Uint8List(limit - 2));
    await writer.flush();
    writer.add(Uint8List.fromList([1, 2, 3, 4]));
    await writer.flush();
    check(writer.savedBytes).equals(limit);
    writer.add(Uint8List.fromList([5, 6]));
    await writer.close();

    check(writer.hasUnsaved).isFalse();
    check(writer.savedBytes).equals(limit);
    final row = (await store.watch('new:', '').first).single;
    check(row.byteCount).equals(limit);
    final pcm = await store.readPcm('long');
    check(pcm.length).equals(limit);
    check(pcm.sublist(limit - 2)).deepEquals([1, 2]);
  });

  test('a recording closes after its chat was deleted, taking no more '
      'audio', () async {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'kites',
            title: 'Kites',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    Future<ComposerRecordingWriter> begin(String id) => store.begin(
      id: id,
      scope: 'chat',
      chatId: 'kites',
      onFailure: () => fail('nothing is left to save it for'),
    );
    final begun = await begin('begun');
    final empty = await begin('empty');
    begun.add(Uint8List.fromList([1, 2]));
    await begun.flush();
    // The chat's row stays until the server confirms the deletion.
    await db.update(db.chats).write(const ChatsCompanion(deleted: Value(true)));
    for (final writer in [begun, empty]) {
      writer.add(Uint8List.fromList([3, 4]));
      await writer.close();
      check(writer.hasUnsaved).isFalse();
    }

    check(begun.savedBytes).equals(2);
    check(await store.readPcm('begun')).deepEquals([1, 2]);
    // Nothing saved: whoever closes it discards it.
    check(empty.savedBytes).equals(0);
  });

  test('the saved recordings are those begun before it asked, not one begun '
      'before it was answered', () async {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'kites',
            title: 'Kites',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    await record('before', 'kites');

    final asked = store.savedIds('chat', 'kites');
    final after = record('after', 'kites');

    check(await asked).deepEquals(['before']);
    await after;
    check(await store.savedIds('chat', 'kites')).unorderedEquals([
      'before',
      'after',
    ]);
  });

  test('a recording is listed once it holds audio, and stored for a send to '
      'clear before', () async {
    Future<List<String>> ids(Stream<List<ComposerRecording>> rows) async => [
      for (final row in await rows.first) row.id,
    ];
    final writer = await store.begin(
      id: 'red-kite',
      scope: 'new',
      chatId: '',
      onFailure: () => fail('save failed'),
    );
    addTearDown(writer.close);
    check(await ids(store.watchListed('new', ''))).isEmpty();
    check(await ids(store.watch('new', ''))).deepEquals(['red-kite']);

    writer.add(Uint8List.fromList([1, 0]));
    await writer.flush();

    check(await ids(store.watchListed('new', ''))).deepEquals(['red-kite']);
  });

  test(
    'a failure follows its recording when the chat gets its server id',
    () async {
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'local:kites',
              title: 'Kites',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
      await record('red-kite', 'local:kites');
      store.noteFailure('red-kite', ComposerRecordingFailure.capture);

      await db.composerRecordingsDao.remap('chat', 'local:kites', 'kites');

      final shown = await store.watchFailures('chat', 'kites').first;
      check(shown.keys).deepEquals(['red-kite']);
    },
  );

  test('a failure noted after its recording was discarded is dropped, '
      'whenever the late note lands', () async {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'kites',
            title: 'Kites',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    await record('red-kite', 'kites');
    // A transcription read the recording before the discard; the discard's
    // write and its clear finish; only then does its failure come back.
    store.noteFailure('red-kite', ComposerRecordingFailure.transcription);
    await store.discard('red-kite');
    check(store.failureOf('red-kite')).isNull();
    store.noteFailure('red-kite', ComposerRecordingFailure.transcription);
    check(store.failureOf('red-kite')).isNull();
  });

  group('pcmOfWav', () {
    final pcm = Uint8List.fromList(List<int>.generate(3200, (i) => i % 251));

    test('reads back what pcm16Wav wrote', () {
      check(pcmOfWav(pcm16Wav(pcm))).deepEquals(pcm);
    });

    test('skips chunks it does not need', () {
      final wav = pcm16Wav(pcm);
      // A `LIST` chunk (odd-sized, so padded) between `fmt ` and `data`.
      final list = Uint8List.fromList([
        ...'LIST'.codeUnits, 3, 0, 0, 0, 1, 2, 3, 0, //
      ]);
      final withList = Uint8List.fromList([
        ...wav.sublist(0, 36),
        ...list,
        ...wav.sublist(36),
      ]);
      check(pcmOfWav(withList)).deepEquals(pcm);
    });

    test('refuses what the recognizer does not take', () {
      Uint8List changed(int at, int value, {int bytes = 4}) {
        final wav = pcm16Wav(pcm);
        final header = ByteData.sublistView(wav);
        bytes == 4
            ? header.setUint32(at, value, Endian.little)
            : header.setUint16(at, value, Endian.little);
        return wav;
      }

      for (final wav in [
        Uint8List.fromList([1, 2, 3]),
        changed(24, 44100), // not 16 kHz
        changed(22, 2, bytes: 2), // stereo
        changed(34, 8, bytes: 2), // 8-bit
        changed(20, 3, bytes: 2), // not PCM
        changed(40, 1 << 20), // data runs past the end
        Uint8List.sublistView(pcm16Wav(pcm), 0, 36), // no data
      ]) {
        check(() => pcmOfWav(wav)).throws<FormatException>();
      }
    });
  });
}
