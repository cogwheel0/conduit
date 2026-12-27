import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:drift/drift.dart' show QueryExecutor, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What a draft holds beside its words, as it is stored.
void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);

  late AppDatabase db;
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
  });

  Future<void> chat(String id) => db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(id: id, title: 'Tides', createdAt: 1, updatedAt: 1),
      );
  Future<List<String>> held(String id) => db.composerItemsDao.read('chat', id);

  test('each is read as it was written', () {
    const file = StoredComposerFile(
      name: 'tides.txt',
      size: 12,
      failed: true,
      kept: 'kept-tides.txt',
      source: '/shared/tides.txt',
      isImage: false,
      destination: AttachmentDestination.libreChat,
      account: 'pier',
    );
    final read = StoredComposerItem.decode(file.encode())! as StoredComposerFile;
    check(read.encode()).equals(file.encode());
    check(read.destination).equals(AttachmentDestination.libreChat);
    check(StoredComposerItem.keptName(file.encode())).equals('kept-tides.txt');

    const page = StoredComposerContext(
      ChatContextAttachment(
        id: 'page',
        type: ChatContextAttachmentType.web,
        displayName: 'Tides',
        url: 'https://tides.example',
        content: 'High at six.',
      ),
    );
    check(StoredComposerItem.decode(page.encode())!.encode())
        .equals(page.encode());
    check(StoredComposerItem.keptName(page.encode())).isNull();
    check(StoredComposerItem.decode('{"kind":"later"}')).isNull();
  });

  test('they follow their chat to its new id, and go with it', () async {
    await chat('local');
    await chat('server');
    await db.composerItemsDao.replace('chat', 'local', ['"a"', '"b"']);
    await db.composerItemsDao.replace('chat', 'server', ['"there"']);
    await db.composerDraftsDao.remapDraft('chat', 'local', 'server');
    check(await held('local')).isEmpty();
    check(await held('server')).deepEquals(['"there"', '"a"', '"b"']);

    await db.chatsDao.hardDelete('server');
    check(await held('server')).isEmpty();
  });

  test('a chat that is gone takes none any more', () async {
    await chat('local:pier');
    await db.composerItemsDao.replace('chat', 'local:pier', ['"tides"']);
    await db.chatsDao.hardDelete('local:pier');
    check(await db.composerItemsDao.everyPayload()).isEmpty();

    await check(
      db.composerItemsDao.replace('chat', 'local:pier', ['"tides"']),
    ).throws<StateError>();
    check(await db.composerItemsDao.everyPayload()).isEmpty();
    await db.composerItemsDao.replace('chat', 'local:pier', const []);
  });

  test('those of new chats move with their drafts', () async {
    await db.composerItemsDao.replace('new:hermes:one:', '', ['"agent"']);
    await db.composerItemsDao.replace('new:', '', ['"there"']);
    await ComposerDraftStore(db).bring(
      where: (scope) => scope.startsWith('new:hermes:'),
      to: 'new:',
      atWrite: () {},
    );
    check(await db.composerItemsDao.read('new:', ''))
        .deepEquals(['"there"', '"agent"']);
    check(await db.composerItemsDao.newChatScopes()).deepEquals(['new:']);
  });

  test('an earlier version\'s database takes them, and tells the files it needs',
      () async {
    final directory = await Directory.systemTemp.createTemp('conduit_items_');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/server_pier.sqlite');
    var stored = AppDatabase(NativeDatabase(file));
    await stored.customStatement('DROP TABLE composer_items');
    await stored.customStatement(
      'ALTER TABLE attachment_queue DROP COLUMN source_path',
    );
    await stored.customStatement('PRAGMA user_version = 17');
    await stored.close();
    final manager = DatabaseManager(databaseDirectory: () async => directory);
    check(await manager.storedFileNames()).isEmpty();

    stored = AppDatabase(NativeDatabase(file));
    await stored.composerItemsDao.replace('new:', '', [
      const StoredComposerFile(
        name: 'tides.txt',
        size: 12,
        kept: 'kept-tides.txt',
      ).encode(),
    ]);
    check(await stored.attachmentQueueDao.getAll()).isEmpty();
    await stored.close();
    check(await manager.storedFileNames()).deepEquals({'kept-tides.txt'});
  });

  test('the files of drafts kept on this device are needed too', () async {
    final directory = await Directory.systemTemp.createTemp('conduit_items_');
    addTearDown(() => directory.delete(recursive: true));
    final container = ProviderContainer(
      overrides: [
        databaseOpenerProvider.overrideWithValue(_DatabasesIn(directory)),
      ],
    );
    addTearDown(container.dispose);
    final manager = container.read(directLocalDatabaseManagerProvider);
    await manager
        .openForServerId(kDirectLocalDatabaseId)
        .composerItemsDao
        .replace('new:', '', [
          const StoredComposerFile(
            name: 'tides.txt',
            size: 12,
            kept: 'kept-tides.txt',
          ).encode(),
        ]);
    check(await manager.storedFileNames()).deepEquals({'kept-tides.txt'});
    await manager.closeActive();
    check(await manager.storedFileNames()).deepEquals({'kept-tides.txt'});
  });

  // An older version runs no step on a newer database, and sets its own version.
  test('they are there again after an older version was used', () async {
    final directory = await Directory.systemTemp.createTemp('conduit_items_');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/server_pier.sqlite');
    var stored = AppDatabase(NativeDatabase(file));
    await stored.composerItemsDao.replace('new:', '', ['"tides"']);
    await stored.customStatement('PRAGMA user_version = 17');
    await stored.close();

    stored = AppDatabase(NativeDatabase(file));
    check(await stored.composerItemsDao.read('new:', '')).deepEquals(['"tides"']);
    check(await stored.attachmentQueueDao.getAll()).isEmpty();
    await stored.close();
  });
}

final class _DatabasesIn implements DatabaseOpenerPort {
  const _DatabasesIn(this._directory);

  final Directory _directory;

  @override
  Future<Directory> databaseDirectory() async => _directory;

  @override
  QueryExecutor open(String name) =>
      NativeDatabase(File('${_directory.path}/$name.sqlite'));
}
