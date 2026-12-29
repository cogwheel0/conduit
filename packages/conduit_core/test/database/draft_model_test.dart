import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Kites, which nobody picked: the account's own.
const _usual = StoredComposerModel(
  id: 'kites',
  name: 'Kites',
  service: 'openWebUi',
  usual: true,
);

const _none = StoredComposerModel.undecided;

/// One of the models that a Hermes gateway lists.
const _gateways = StoredComposerModel(
  id: 'hermes:agent:pricier',
  name: 'Pricier',
  service: 'hermes',
  hermesOwner: 'owner-1',
);

/// The model that a new chat's unsent words are for is stored with them.
void main() {
  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );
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
  const onDevice = StoredComposerModel(
    id: 'direct:apple-on-device:x',
    name: 'On-Device',
    service: 'direct:apple-on-device',
  );
  final file = const StoredComposerFile(
    id: 'file-1',
    name: 'tides.txt',
    size: 5,
  ).encode();

  /// As the next run of the app reads it.
  Future<String?> model([String scope = 'new:']) async =>
      (await ComposerDraftStore(db).readModel(scope, ''))?.encode();

  /// The app ended with [text] on its way to [to], sent from New Chat's draft or,
  /// not [withItems], from another box.
  Future<void> lost(
    String text, {
    StoredComposerModel to = hermes,
    bool withItems = true,
  }) => store.sending(
    '00000000-0000-4000-8000-000000000001',
    'new:',
    '',
    SentWords(text, plain: true),
    withItems: withItems,
    takes: withItems,
    model: to,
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

  test('a message on its way takes the model along only where nothing else is in '
      'the draft', () async {
    for (final (draft, left) in [
      ('{"v":1,"text":"When is it low?"}', false),
      ('{"v":1,"text":"Pack the kite.\\n\\nWhen is it low?"}', true),
      (
        coverDraft('{"v":1,"text":"When is it low?"}', (
          draft: '{"v":1,"text":"Pack the kite."}',
          since: DateTime.utc(2026),
        )),
        true,
      ),
    ]) {
      await store.save('new:', '', draft);
      await store.saveModel('new:', '', hermes);
      const id = '00000000-0000-4000-8000-000000000001';
      await store.sending(id, 'new:', '', const SentWords('When is it low?'));
      check(
        (await store.readModel('new:', ''))?.encode(),
        because: draft,
      ).equals(left ? hermes.encode() : null);
      await store.safe(id);
    }
  });

  test('nor where a file or a recording is beside the same words', () async {
    const id = '00000000-0000-4000-8000-000000000001';
    const words = '{"v":1,"text":"When is it low?"}';
    await store.save('new:', '', words);
    await store.saveItems('new:', '', [file]);
    await store.saveModel('new:', '', hermes);
    Future<String?> left() async =>
        (await store.readModel('new:', ''))?.encode();
    await store.sending(id, 'new:', '', const SentWords('When is it low?'));
    check(await left(), because: 'its own file').isNull();
    final another = const StoredComposerFile(
      id: 'file-2',
      name: 'ropes.txt',
      size: 5,
    ).encode();
    await store.saveItems('new:', '', [file, another]);
    check(await left()).equals(hermes.encode());
    await store.saveItems('new:', '', [file]);
    check(await left()).isNull();
    final writer = await store.recordings.begin(
      id: 'recording-1',
      scope: 'new:',
      chatId: '',
      onFailure: () {},
    );
    writer.add(Uint8List(3200));
    await writer.close();
    check(await left()).equals(hermes.encode());
  });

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

  test('a message that never got there comes back for the model it went to',
      () async {
    await store.saveModel('new:', '', hermes);
    await store.save('new:', '', 'Ferry?');
    await lost('Ferry?');
    check(await model()).equals(hermes.encode());
  });

  test('so does one that nobody picked a model for, whatever is usual by then',
      () async {
    await lost('Ferry?', to: _usual);
    check(await model()).equals(other.encode());
    check(await store.readItems('new:', '')).isEmpty();
  });

  // Quick Ask's words for this device's model must not go to a server.
  test('a message from another box is not for the model of the draft', () async {
    await store.saveModel('new:', '', other);
    await lost('Only here', to: onDevice, withItems: false);
    check(await model(), because: 'New Chat is empty')
        .equals(onDevice.encode());
    check(await store.read('new:', '')).equals('Only here');
  });

  test('nor is it where it meets the words of the draft', () async {
    await store.saveModel('new:', '', other);
    await store.save('new:', '', 'And kites?');
    await lost('Only here', to: onDevice, withItems: false);
    check(await model()).equals(StoredComposerModel.undecided.encode());
    check(await store.read('new:', '')).equals('And kites?\n\nOnly here');
  });

  test('words without a pick meet a message that had none either', () async {
    await store.save('new:', '', 'And kites?');
    await lost('Ferry?', to: _usual, withItems: false);
    check(await model()).equals(other.encode());
  });

  test('the one rule for what meets in a draft', () {
    const picked = (holds: true, model: hermes);
    const renamed = StoredComposerModel(
      id: 'hermes:agent:default',
      name: 'Old harbour',
      service: 'hermes',
      hermesOwner: 'owner-1',
    );
    const elsewhere = StoredComposerModel(
      id: 'hermes:agent:default',
      name: 'Harbour',
      service: 'hermes',
      hermesOwner: 'owner-2',
    );
    const unpicked = (holds: true, model: null as StoredComposerModel?);
    const sentUnpicked = (holds: true, model: _usual);
    const nothing = (holds: false, model: other);
    const none = StoredComposerModel.undecided;
    for (final (what, parts, expected) in [
      ('nothing', <UnsentPart>[], null),
      ('nobody picked', <UnsentPart>[unpicked, unpicked], null),
      ('a pick', <UnsentPart>[picked], hermes),
      ('a pick, and what holds nothing', <UnsentPart>[nothing, picked], hermes),
      ('the same pick twice', <UnsentPart>[picked, picked], hermes),
      (
        'the same, renamed since',
        <UnsentPart>[picked, (holds: true, model: renamed)],
        hermes,
      ),
      ('two picks', <UnsentPart>[picked, (holds: true, model: other)], none),
      (
        "the same id at another Hermes",
        <UnsentPart>[picked, (holds: true, model: elsewhere)],
        none,
      ),
      ('a pick and none', <UnsentPart>[picked, unpicked], none),
      ('none and a pick', <UnsentPart>[unpicked, picked], none),
      ('a message nobody picked for', <UnsentPart>[sentUnpicked], other),
      ('that, and none', <UnsentPart>[unpicked, sentUnpicked], other),
      ('that, and a pick', <UnsentPart>[sentUnpicked, picked], none),
      (
        'undecided before',
        <UnsentPart>[(holds: true, model: none), picked],
        none,
      ),
    ]) {
      final model = StoredComposerModel.whereMet(parts);
      check(model?.encode(), because: what).equals(expected?.encode());
    }
  });

  test('a recording alone is something that a message can meet', () async {
    final writer = await store.recordings.begin(
      id: 'recording-1',
      scope: 'new:',
      chatId: '',
      onFailure: () {},
    );
    writer.add(Uint8List(3200));
    await writer.close();
    await store.saveModel('new:', '', other);
    await lost('Ferry?', withItems: false);
    check(await model()).equals(StoredComposerModel.undecided.encode());
  });

  test('the same words are for the draft\'s model only if they were sent to it',
      () async {
    for (final (to, expected) in [
      (other, other),
      (hermes, StoredComposerModel.undecided),
    ]) {
      await store.saveModel('new:', '', other);
      await store.save('new:', '', 'Ferry?');
      await lost('Ferry?', to: to, withItems: false);
      check(await model()).equals(expected.encode());
      check(await store.read('new:', '')).equals('Ferry?');
      await db.discardSentWords('new:', '');
      store = ComposerDraftStore(db);
    }
  });

  // On a host whose windows have one draft for all models.
  for (final (what, there, theirs, expected) in [
    ('an empty New Chat', null, null, hermes),
    ('words nobody picked for', ('Kites?', null), null, _none),
    ('words for that agent', ('Kites?', hermes), null, hermes),
    ('words for another model', ('Kites?', other), null, _none),
    ('an empty New Chat, with a pick', null, _gateways, _gateways),
  ]) {
    test('the words of a Hermes connection move to $what', () async {
      if (there case (final words, final model)) {
        await store.save('new:', '', words);
        await store.saveModel('new:', '', model);
      }
      const from = 'new:hermes:owner-1:';
      await store.save(from, '', 'Ferry?');
      await store.saveModel(from, '', theirs);
      await store.bring(
        where: (scope) => scope == from,
        to: 'new:',
        atWrite: () {},
      );
      final now = await ComposerDraftStore(db).readAll('new:', '');
      check(now.text).endsWith('Ferry?');
      check(now.model).isNotNull().has(
        (it) => it.isSameAs(expected),
        'the expected one',
      ).isTrue();
      check(now.items).isEmpty();
    });
  }

  test('a message whose model was not known is for none', () async {
    await lost('Ferry?', to: StoredComposerModel.undecided);
    check(await model()).equals(StoredComposerModel.undecided.encode());
  });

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
