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
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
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

  test('they go, too, when the app ends in the middle, the server '
      'kept', () async {
    final item = await record('owui');
    final stops = device.clearStops();
    app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true)
        .ignore();
    await stops;
    PreferencesStore.resumeWritesAfterAppDataClear();
    SecureCredentialStorage.resumeDirectIdentityWritesAfterAppDataClear();

    final next = await device.start(
      overrides: [noteAudioUploadStoreProvider.overrideWithValue(store)],
    );
    // Its account is still one of those here.
    check(
      (await next.storage.getServerConfigsStrict()).map((it) => it.id),
    ).contains('owui');
    await next.container.read(removeLeftNoteRecordingsProvider)();
    check(isHere(item)).isFalse();
    check(await store.holds()).isFalse();
  });

  test('an account\'s recordings go whatever becomes of its database', () async {
    final own = await record('owui');
    final other = await record('work');
    final broken = ProviderContainer(
      overrides: [
        noteAudioUploadStoreProvider.overrideWithValue(store),
        databaseManagerProvider.overrideWithValue(_Stuck()),
      ],
    );
    addTearDown(broken.dispose);
    await check(
      broken.read(openWebUiDatabasePurgeProvider)('owui'),
    ).throws<FileSystemException>();
    check(isHere(own)).isFalse();
    check(isHere(other)).isTrue();
  });

  test('a database that will not go takes nothing that a new sign-in '
      'records', () async {
    final before = await record('owui', noteId: 'coffee');
    PendingNoteAudioUpload? recordedSince;
    final again = await device.start(
      save: ['owui'],
      overrides: [
        noteAudioUploadStoreProvider.overrideWithValue(store),
        databaseManagerProvider.overrideWith((ref) {
          final manager = _StuckAtFirst(
            opener: () => ref.read(databaseOpenerProvider),
            stuck: () async {
              // Nobody signs in again before the old ones are gone.
              while (isHere(before)) {
                await Future<void>.delayed(Duration.zero);
              }
              recordedSince = await record('owui');
            },
          );
          ref.onDispose(manager.closeAll);
          return manager;
        }),
      ],
    );
    await again.container.read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: false);
    check(isHere(before)).isFalse();
    check(recordedSince).isNotNull();
    check(isHere(recordedSince!)).isTrue();
  });

  for (final keep in [true, false]) {
    test('one that could not be deleted is out of reach at once, and gone after '
        'the next start${keep ? ', the server kept, too' : ''}', () async {
      final item = File((await record('owui')).localPath);
      final stuck = item.parent;
      Future<void> mode(String mode) =>
          Process.run('chmod', [mode, stuck.path]).then((_) {});
      Iterable<File> files() => folder
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => p.basename(file.path) == p.basename(item.path));
      await mode('500');
      addTearDown(() async {
        for (final file in files()) {
          await Process.run('chmod', ['700', file.parent.path]);
        }
      });
      await app
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: keep);
      check(await store.holds()).isFalse();

      for (final file in files().toList()) {
        await Process.run('chmod', ['700', file.parent.path]);
      }
      await clean();
      check(files()).isEmpty();
    }, testOn: '!windows');
  }

  test('one bad record leaves the clean-up of the others alone', () async {
    final bad = await record('gone', noteId: 'bad');
    final left = await record('gone');
    final manifest = File(
      p.join(File(bad.localPath).parent.path, 'manifest.json'),
    );
    await manifest.writeAsString(
      (await manifest.readAsString()).replaceAll(bad.id, 'another-id'),
    );
    check(await clean()).equals(1);
    check(isHere(bad)).isTrue();
    check(isHere(left)).isFalse();
  });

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

/// Databases that can't be deleted.
final class _Stuck extends DatabaseManager {
  @override
  Future<void> deleteFor(String serverId) =>
      throw const FileSystemException('busy');
}

/// Databases that go at the second try; [stuck] runs before the first one
/// fails.
final class _StuckAtFirst extends DatabaseManager {
  _StuckAtFirst({required super.opener, required this.stuck});

  final Future<void> Function() stuck;
  var _tried = false;

  @override
  Future<void> deleteAllServerDatabases({Set<String>? only}) async {
    if (!_tried) {
      _tried = true;
      await stuck();
      throw const FileSystemException('busy');
    }
    await super.deleteAllServerDatabases(only: only);
  }
}
