import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// The model that a new chat's unsent words are for is stored with them.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;
  late ComposerDraftStore store;
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    store = ComposerDraftStore(db);
  });
  tearDown(() => db.close());

  const hermes = StoredComposerModel(
    id: 'hermes:agent:default',
    name: 'Harbour',
    service: 'hermes',
    hermesOwner: 'owner-1',
  );
  const other = StoredComposerModel(
    id: 'kites',
    name: 'Kites',
    service: 'openWebUi',
  );
  final file = const StoredComposerFile(
    id: 'file-1',
    name: 'tides.txt',
    size: 5,
  ).encode();

  /// As the next run of the app reads it.
  Future<String?> model([String scope = 'new:']) async =>
      (await ComposerDraftStore(db).readModel(scope, ''))?.encode();

  Future<void> lost(String text, {bool withItems = true}) => store.sending(
    '00000000-0000-4000-8000-000000000001',
    'new:',
    '',
    SentWords(text, plain: true),
    withItems: withItems,
    takes: true,
  );

  for (final (what, write) in <(String, Future<void> Function())>[
    ('words', () => store.save('new:', '', 'Ferry?')),
    ('a file', () async => store.saveItems('new:', '', [file])),
  ]) {
    test('it is there as long as $what', () async {
      await store.saveModel('new:', '', hermes);
      check(await model(), because: 'nothing is unsent').isNull();
      await write();
      check(await model()).equals(hermes.encode());
      check(await model('new:shore')).isNull();
      await store.save('new:', '', '');
      await store.saveItems('new:', '', const []);
      check(await model()).isNull();
    });
  }

  test('nobody picked one: there is none', () async {
    await store.saveModel('new:', '', hermes);
    await store.save('new:', '', 'Ferry?');
    await store.saveModel('new:', '', null);
    check(await model()).isNull();
    check(await db.composerItemsDao.everyPayload()).isEmpty();
  });

  test('what else the draft holds is told and stored without it', () async {
    await store.saveModel('new:', '', hermes);
    await store.saveItems('new:', '', [file]);
    check(await store.readItems('new:', '')).deepEquals([file]);
    await store.putWithWords('new:', '', const [], (_) => 'Ferry?');
    check(await store.readItems('new:', '')).isEmpty();
    check(await model()).equals(hermes.encode());
  });

  for (final withItems in [true, false]) {
    test('a message that never got there comes back for it, '
        '${withItems ? 'with' : 'without'} what was beside it', () async {
      await store.saveModel('new:', '', hermes);
      await store.save('new:', '', 'Ferry?');
      await lost('Ferry?', withItems: withItems);
      check(await model()).equals(hermes.encode());
    });
  }

  for (final (what, now, expected) in [
    ('the same model', hermes, hermes),
    ('another model', other, StoredComposerModel.undecided),
    ('the usual model', null, StoredComposerModel.undecided),
  ]) {
    test('that message meets words for $what', () async {
      await store.saveModel('new:', '', hermes);
      await store.save('new:', '', 'Ferry?');
      await lost('Ferry?');
      await store.saveModel('new:', '', now);
      await store.save('new:', '', 'And kites?');
      check(await model()).equals(expected.encode());
      check(await store.read('new:', '')).equals('And kites?\n\nFerry?');
    });
  }

  test('one of a later version is no other', () async {
    await store.save('new:', '', 'Ferry?');
    await db.composerItemsDao.replace('new:', '', ['{"kind":"model","v":2}']);
    check(await model()).equals(StoredComposerModel.undecided.encode());
    check(await store.readItems('new:', '')).isEmpty();
  });

  test('it goes with the draft of a removed Hermes connection', () async {
    const scope = 'new:hermes:owner-1:';
    await store.saveModel(scope, '', hermes);
    await store.save(scope, '', 'Ferry?');
    check(await model(scope)).equals(hermes.encode());
    await db.composerDraftsDao.clearHermes((owner) => owner == 'owner-1');
    check(await db.composerItemsDao.everyPayload()).isEmpty();
  });
}
