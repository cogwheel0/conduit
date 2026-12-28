/// The recordings that wait for their notes go with their account, and those
/// that earlier sign-outs left go once nobody can find them.
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/notes/services/left_note_recordings.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:fake_async/fake_async.dart';
import 'package:path/path.dart' as p;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/two_kinds_device.dart';

void main() {
  late TwoKindsDevice device;
  late TwoKindsProcess process;
  late ProviderContainer app;
  late Directory folder;
  late NoteAudioUploadStore store;

  Future<PendingNoteAudioUpload> record(
    String serverId, {
    String noteId = 'tea',
  }) async {
    final file = File(p.join(folder.path, 'cache-$serverId-$noteId.m4a'));
    await file.writeAsBytes([1, 2]);
    return store.stage(
      source: file,
      serverId: serverId,
      accountId: 'user:ada',
      noteId: noteId,
      fileName: 'tea.m4a',
    );
  }

  Future<int> clean() => app.read(removeLeftNoteRecordingsProvider)();
  bool isHere(PendingNoteAudioUpload item) => File(item.localPath).existsSync();

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('left-recordings');
    addTearDown(() => folder.delete(recursive: true));
    store = NoteAudioUploadStore(
      applicationSupportDirectory: () async => folder,
      temporaryDirectory: () async => folder,
    );
    device = await TwoKindsDevice.open();
    addTearDown(device.close);
    process = await device.start(
      save: ['owui', 'work'],
      overrides: [noteAudioUploadStoreProvider.overrideWithValue(store)],
    );
    app = process.container;
    await process.opened();
  });

  test('a recording counts as a note that is only here', () async {
    final asked = app.read(keptOnlyHereProvider.notifier);
    check(await asked.read()).equals((chats: false, notes: false));
    await record('owui');
    check(await asked.read()).equals((chats: false, notes: true));
    check(await asked.ofAccount('owui')).equals((chats: false, notes: true));
    check(await asked.ofAccount('work')).equals((chats: false, notes: false));
  });

  test('signing out of an account takes its recordings and no others', () async {
    final own = await record('owui');
    final other = await record('work');
    await process.switcher.signOutOfOpenWebUi('owui', force: true);
    check(isHere(own)).isFalse();
    check(isHere(other)).isTrue();
  });

  for (final keep in [true, false]) {
    test('signing out of everything takes them all'
        '${keep ? ', the server kept, too' : ''}', () async {
      final recordings = [await record('owui'), await record('work')];
      await app
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: keep);
      check(recordings.where(isHere)).isEmpty();
    });
  }

  test('of those left by earlier sign-outs, only what nobody can find '
      'goes', () async {
    final database = app.read(appDatabaseProvider)!;
    await database
        .into(database.notes)
        .insert(
          NotesCompanion.insert(
            id: 'coffee',
            title: 'Coffee',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    final left = await record('gone');
    final stays = [
      await record('owui'),
      await record('work'),
      // A note of that id is here, whoever's it is.
      await record('gone', noteId: 'coffee'),
    ];
    check(await clean()).equals(1);
    check(isHere(left)).isFalse();
    check(stays.every(isHere)).isTrue();
    check(await clean()).equals(0);
  });

  test('none goes where an account\'s notes can\'t be read', () async {
    final left = await record('gone');
    final directory = await app.read(databaseOpenerProvider).databaseDirectory();
    await File(
      p.join(
        directory.path,
        '${DatabaseManager.fileNameFor('torn')}.sqlite',
      ),
    ).writeAsString('not a database at all, however long it may be');
    await check(clean()).throws<Object>();
    check(isHere(left)).isTrue();
  });

  test('one that doesn\'t say whose it is stays', () async {
    final left = await record('gone');
    final manifest = File(
      p.join(File(left.localPath).parent.path, 'manifest.json'),
    );
    for (final said in [
      'nothing',
      '{}',
      (await manifest.readAsString()).replaceFirst('"tea"', '"another"'),
    ]) {
      await manifest.writeAsString(said);
      check(await clean()).equals(0);
      check(isHere(left)).isTrue();
    }
  });

  test('it runs once, well after the start', () => fakeAsync((time) {
    var runs = 0;
    final container = ProviderContainer(
      overrides: [
        noteAudioUploadStoreProvider.overrideWithValue(store),
        removeLeftNoteRecordingsProvider.overrideWithValue(() async => ++runs),
      ],
    )..listen(leftNoteRecordingsCleanupProvider, (_, _) {});
    time.elapse(const Duration(seconds: 59));
    check(runs).equals(0);
    time.elapse(const Duration(hours: 1));
    check(runs).equals(1);
    container.dispose();
  }));
}
