import 'dart:convert';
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
    // Nor does it take any more.
    final late = db.composerItemsDao.replace('chat', 'server', ['"late"']);
    await check(late).throws<StateError>();
    check(await db.composerItemsDao.everyPayload()).isEmpty();
    await db.composerItemsDao.replace('chat', 'server', const []);
  });

  test('messages that were not sent go behind the draft, words and '
      'items', () async {
    await chat('pier');
    final store = ComposerDraftStore(db);
    Future<void> put(List<String> texts, List<String> items) => store.whileOpen(
      () => store.putWithWords(
        'chat',
        'pier',
        items,
        (row) => draftWithMessages(row, texts),
      ),
    );
    Map<String, dynamic> draft(String row) =>
        jsonDecode(row) as Map<String, dynamic>;

    await put([r'Ask <@M:tide|Tide 2> and <$log|Log>', '', '1 < 2'], ['"a"']);
    await put(['Then rest'], ['"a"', '"b"']);
    final row = (await store.read('chat', 'pier'))!;
    check(draft(row)['text'])
        .equals('Ask @Tide 2 and \$Log\n\n1 < 2\n\nThen rest');
    check(draft(row)['mentions'] as List).deepEquals([
      {
        'start': 4, 'end': 11, 'idType': 'M', //
        'id': 'tide', 'label': 'Tide 2', 'kind': 'entity',
      },
      {
        'start': 16, 'end': 20, 'idType': 'M', //
        'id': 'log', 'label': 'Log', 'kind': 'skill',
      },
    ]);
    check(await held('pier')).deepEquals(['"a"', '"b"']);

    // Under a text that the app put in lies the person's own draft.
    final since = DateTime.utc(2026);
    await store.save(
      'chat',
      'pier',
      coverDraft('{"v":1,"text":"Put in"}', (draft: row, since: since)),
    );
    await put(['Last'], ['"c"']);
    final covered = uncoverDraft((await store.read('chat', 'pier'))!);
    check(draft(covered.shown)['text']).equals('Put in\n\nLast');
    check(draft(covered.covered!.draft!)).deepEquals(draft(row));

    check(draftWithMessages('Plain', ['One', '<@M:tide|Tide 2>'], plain: true))
        .equals('Plain\n\nOne\n\n<@M:tide|Tide 2>');
  });

  test('words and items are stored together or not at all', () async {
    await chat('quay');
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON composer_items '
      "BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    final store = ComposerDraftStore(db);
    await check(
      store.whileOpen(
        () => store.putWithWords('chat', 'quay', ['"a"'], (_) => 'One'),
      ),
    ).throws<Object>();
    check(await store.read('chat', 'quay')).isNull();
  });

  test('nothing moves into the draft of a Hermes connection that is gone, and '
      'it stays where it was', () async {
    await db.composerItemsDao.replace('new:', '', ['"map"']);
    await db.composerDraftsDao.clearHermes((owner) => owner == 'one');
    await check(
      db.composerItemsDao.move('new:', '', 'new:hermes:one:', ''),
    ).throws<StateError>();
    check(await db.composerItemsDao.read('new:', '')).deepEquals(['"map"']);
    await db.composerItemsDao.move('new:', '', 'new:hermes:two:', '');
    check(await db.composerItemsDao.read('new:hermes:two:', ''))
        .deepEquals(['"map"']);
  });

  test('those of new chats move with their drafts', () async {
    await db.composerItemsDao.replace('new:hermes:one:', '', ['"agent"']);
    await db.composerItemsDao.replace('new:', '', ['"there"']);
    await ComposerDraftStore(db).bring(
      where: (scope) => scope.startsWith('new:hermes:'),
      to: 'new:',
      atWrite: () {},
    );
    // Neither says what the other was for: that is picked before it is sent.
    check(await db.composerItemsDao.read('new:', '')).deepEquals([
      '"there"',
      '"agent"',
      StoredComposerModel.undecided.encode(),
    ]);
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
