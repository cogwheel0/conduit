import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// What is kept of a sent message goes wherever its draft goes.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  var ids = 0;
  final file = const StoredComposerFile(
    id: 'file-1',
    name: 'tides.txt',
    size: 5,
    kept: 'kept-tides.txt',
  ).encode();

  /// The app ended with [text], sent from [scope]/[chatId] with a file.
  Future<void> sent(String scope, String chatId, [String text = 'Rope?']) async {
    final store = ComposerDraftStore(db);
    await store.saveItems(scope, chatId, [file]);
    await store.sending(
      '00000000-0000-4000-8000-${'${++ids}'.padLeft(12, '0')}',
      scope,
      chatId,
      SentWords(text, plain: true),
      takes: true,
    );
  }

  Future<String?> draft(String scope, [String chatId = '']) =>
      ComposerDraftStore(db).read(scope, chatId);

  Future<bool> nothingLeft() async =>
      (await db.select(db.composerDrafts).get()).isEmpty &&
      (await db.composerItemsDao.everyPayload()).isEmpty;

  Future<void> storeChat(String id) => db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: id,
          title: 'Kites',
          createdAt: 1,
          updatedAt: 1,
        ),
      );

  // Rope? | Knots? | Tide?, whose second question is edited.
  for (final (chat, now, taken) in [
    // Everything after it goes with the old one.
    (['Rope?', 'Sails?'], 'Sails?', true),
    (['Rope?', 'Sails?', 'Wind?'], 'Sails?', true),
    (['Rope?', 'Knots?', 'Tide?'], 'Sails?', false),
    (['Rope?', 'Knots?'], 'Sails?', false),
    // Asked elsewhere in the chat, too.
    (['Rope?', 'Knots?', 'Tide?'], 'Tide?', false),
    (['Rope?', 'Tide?'], 'Tide?', true),
    (['Rope?', 'Knots?', 'Tide?'], 'Rope?', false),
    (['Rope?', 'Rope?'], 'Rope?', true),
    // Its newest messages alone were read.
    (['Sails?'], 'Sails?', true),
    (['Knots?', 'Tide?'], 'Sails?', false),
    // Unchanged, it was asked again: the chat has the words.
    (['Rope?', 'Knots?'], 'Knots?', true),
    (<String>[], 'Sails?', false),
  ]) {
    test('of "$now", edited from "Knots?", $chat has ${taken ? 'it' : 'none'}', () {
      const edit = EditedQuestion(was: 'Knots?', after: 'Rope?');
      check(edit.isTakenIn(chat, now)).equals(taken);
    });
  }

  test('its file is needed as long as it is kept', () async {
    await sent('new:', '');
    check(
      (await db.composerItemsDao.everyPayload()).map(
        StoredComposerItem.keptName,
      ),
    ).deepEquals(['kept-tides.txt']);
    check(await draft('new:')).equals('Rope?');
    check(await db.composerItemsDao.read('new:', '')).deepEquals([file]);
  });

  test('two sent one after the other come back in that order', () async {
    await sent('new:', '', 'First');
    await sent('new:', '', 'Second');
    check(await draft('new:')).equals('First\n\nSecond');
    check(
      await db.composerItemsDao.read('new:', ''),
      because: 'the same file',
    ).deepEquals([file]);
  });

  for (final (what, forget) in <(String, Future<void> Function(AppDatabase))>[
    (
      'when its Hermes connection is removed',
      (db) => db.composerDraftsDao.clearHermes((owner) => owner == 'gone'),
    ),
    (
      'at the start, when that was removed before',
      (db) => db.composerDraftsDao.clearHermes((owner) => owner != 'stays'),
    ),
  ]) {
    test('it goes $what, and no other', () async {
      await sent('hermes:gone', 'session-1');
      await sent('new:hermes:gone:shore', '');
      check(await db.composerDraftsDao.hermesOwners()).deepEquals({'gone'});
      await forget(db);
      check(await nothingLeft()).isTrue();

      await sent('hermes:stays', 'session-1');
      await sent('new:', '');
      await forget(db);
      check(await draft('hermes:stays', 'session-1')).equals('Rope?');
      check(await draft('new:')).equals('Rope?');
    });
  }

  test('it goes with its deleted chat, and none is kept after that', () async {
    await storeChat('kites');
    await sent('chat', 'kites');
    await db.composerDraftsDao.deleteChatDraft('kites');
    check(await nothingLeft()).isTrue();

    await sent('hermes:harbour', 'session-1');
    await db.composerDraftsDao.forgetHermesChat('harbour', 'session-1');
    await sent('hermes:harbour', 'session-1');
    check(await nothingLeft()).isTrue();
  });

  test('it follows its chat to the id the server gives it', () async {
    await storeChat('local:kites');
    await storeChat('kites');
    await sent('chat', 'local:kites');
    await db.composerDraftsDao.remapDraft('chat', 'local:kites', 'kites');
    check(await draft('chat', 'kites')).equals('Rope?');
  });

  test('new chats of a Hermes model brought together keep theirs', () async {
    await sent('new:hermes:harbour:', '');
    final store = ComposerDraftStore(db);
    await store.save('new:hermes:harbour:', '', 'And the tail?');
    await store.bring(
      where: (scope) => scope.startsWith('new:hermes:') && scope.endsWith(':'),
      to: 'new:',
      atWrite: () {},
    );
    check(await draft('new:')).equals('And the tail?\n\nRope?');
  });
}
