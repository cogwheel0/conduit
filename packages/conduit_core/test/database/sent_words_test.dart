import 'dart:convert';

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

  // Hermes had Rope? (row 1), Knots? (3) and Tide? (5), up to row 6. The second is
  // edited, or was never there.
  const knots = EditPlace.inside(row: 3, seen: 6);
  const never = EditPlace.inside(seen: 6);
  const rope = (row: 1, text: 'Rope?');
  const old = [rope, (row: 3, text: 'Knots?'), (row: 5, text: 'Tide?')];
  for (final (place, chat, now, taken) in [
    // Everything from its row on went with the old one.
    (knots, [rope, (row: 7, text: 'Sails?')], 'Sails?', true),
    (knots, [rope, (row: 7, text: 'Sails?'), (row: 9, text: 'Oars?')], 'Sails?', true),
    (knots, [rope, (row: 7, text: 'Rope?')], 'Rope?', true),
    (knots, [rope, (row: 7, text: 'Tide?')], 'Tide?', true),
    // Its row stands: the same words elsewhere are no proof, nor what was there.
    (knots, old, 'Sails?', false),
    (knots, old, 'Tide?', false),
    (knots, old, 'Rope?', false),
    (knots, old, 'Knots?', false),
    // Another device went on there.
    (knots, [rope, (row: 7, text: 'Oars?'), (row: 9, text: 'Sails?')], 'Sails?', false),
    (knots, [rope], 'Rope?', false),
    (knots, <HermesQuestion>[], 'Sails?', false),
    // Put behind the rest.
    (never, [...old, (row: 7, text: 'Rope?')], 'Rope?', true),
    (never, old, 'Rope?', false),
    (const EditPlace.inside(), [rope], 'Rope?', true),
    // In a session of its own, after what was said before.
    (const EditPlace.into('new'), [(row: null, text: 'Sails?')], 'Sails?', true),
    (const EditPlace.into('new'), <HermesQuestion>[], 'Sails?', false),
    (const EditPlace.into('new', behind: 1), [rope], 'Rope?', false),
    (const EditPlace.into('new', behind: 1), [rope, rope], 'Rope?', true),
  ]) {
    test('of "$now", put ${place.session ?? 'at ${place.row} after ${place.seen}'}, '
        '$chat has ${taken ? 'it' : 'none'}', () {
      check(place.isTakenIn(chat, now)).equals(taken);
    });
  }

  test('an edit stays with its chat as that goes on in the session made for it',
      () async {
    await storeChat('old');
    for (final (id, place) in [
      ('1' * 36, const EditPlace.into('fresh')),
      ('2' * 36, null),
    ]) {
      await db.putSentWords(
        id,
        'chat',
        'old',
        const SentWords('Sails?').at(place),
        withItems: false,
        takes: false,
      );
    }
    await db.moveSentWords('chat', 'old', 'chat', 'local:hermes_fresh');
    final rows = await db.select(db.composerDrafts).get();
    check({for (final row in rows) row.scope.split(':').last[0]: row.chatId})
        .deepEquals({'1': 'old', '2': 'local:hermes_fresh'});
  });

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

  /// What was picked in a plain draft, `$Log` at each of [starts].
  String picked(List<int> starts) => jsonEncode({
    'kind': 'mentions',
    'mentions': [
      for (final start in starts)
        {'start': start, 'end': start + 4, 'id': 'log', 'label': 'Log'},
    ],
  });

  /// The app ended with [text], sent from New Chat with [own] picked in it, while
  /// [items] were stored beside the draft. With [takes] its box was emptied.
  Future<void> sentWith(
    String text,
    String? own, {
    List<String> items = const [],
    bool takes = true,
  }) =>
      ComposerDraftStore(db).saveItems('new:', '', items).then(
        (_) => ComposerDraftStore(db).sending(
          '00000000-0000-4000-8000-${'${++ids}'.padLeft(12, '0')}',
          'new:',
          '',
          SentWords(text, plain: true),
          picked: own,
          takes: takes,
        ),
      );

  test('what was picked in one that comes back is where its words are', () async {
    final store = ComposerDraftStore(db);
    await sentWith(r'Ask $Log', picked([4]), items: [file]);
    await sentWith(r'🌊 $Log or $Log', picked([3, 11]));
    // Typed since: nothing was picked in these.
    await store.save('new:', '', r'Ask $Log too');
    final draft = await store.readAll('new:', '');
    check(draft.text)
        .equals('Ask \$Log too\n\nAsk \$Log\n\n🌊 \$Log or \$Log');
    check(draft.items).deepEquals([file, picked([18, 27, 35])]);
  });

  test('it is behind what was picked in newer words', () async {
    final store = ComposerDraftStore(db);
    await sentWith(r'Ask $Log', picked([4]));
    await store.putWithWords('new:', '', [picked([0])], (_) => r'$Log first');
    final draft = await store.readAll('new:', '');
    check(draft.text).equals('\$Log first\n\nAsk \$Log');
    check(draft.items).deepEquals([picked([0, 16])]);
  });

  test('it stays where its words are still in the box', () async {
    final store = ComposerDraftStore(db);
    // It is sent without the spaces around it.
    for (final (box, at) in [(r'Ask $Log', 4), ('\n Ask \$Log ', 6)]) {
      await store.save('new:', '', box);
      await sentWith(
        r'Ask $Log',
        picked([4]),
        items: [
          picked([at]),
        ],
        takes: false,
      );
      final draft = await store.readAll('new:', '');
      check(draft.text).equals(box);
      check(draft.items).deepEquals([
        picked([at]),
      ]);
    }
  });

  test('what its draft was stored with does not count, a moment behind it', () async {
    for (final (stored, own) in [
      // Picked just before it was sent.
      (null, picked([4])),
      // Taken out just before.
      (picked([4]), null),
      // Its draft began with a space.
      (picked([5]), picked([4])),
    ]) {
      await sentWith(r'Ask $Log', own, items: [?stored, file]);
      final store = ComposerDraftStore(db);
      final draft = await store.readAll('new:', '');
      check(draft.text).equals(r'Ask $Log');
      check(draft.items).deepEquals([file, ?own]);
      await store.save('new:', '', '');
    }
  });

  /// [text] waits in the queue of New Chat's chat, as it would go out.
  Future<void> waits(String text, double place, {bool takes = false}) =>
      ComposerDraftStore(db).waiting(
        '00000000-0000-4000-8000-${'${++ids}'.padLeft(12, '0')}',
        'new:',
        '',
        SentWords(text, plain: true, place: place),
        const [],
        takes: takes,
      );

  /// The names picked in [draft], and how each stands in its words.
  List<(Object?, String)> named(({String text, List<String> items}) draft) => [
    for (final item in draft.items)
      if (jsonDecode(item) case {'mentions': final List<dynamic> mentions})
        for (final mention in mentions)
          (
            (mention as Map)['id'],
            draft.text.substring(
              mention['start'] as int,
              mention['end'] as int,
            ),
          ),
  ];

  test('what was picked in ones that waited is where their words are', () async {
    final store = ComposerDraftStore(db);
    await waits(r'🌊 <$log|Log> first', 1);
    await waits(r'And <@U:wren|Wren>', 2);
    // Typed since: nothing was picked in these.
    await store.save('new:', '', r'🌊 $Log too');
    final (:text, :items, model: _) = await store.readAll('new:', '');
    check(text).equals('🌊 \$Log too\n\n🌊 \$Log first\n\nAnd @Wren');
    check(named((text: text, items: items)))
        .deepEquals([('log', r'$Log'), ('wren', '@Wren')]);
    check(text.indexOf(r'$Log', 8)).equals(
      ((jsonDecode(items.single) as Map)['mentions'] as List).first['start']
          as int,
    );
  });

  test('what was picked leaves the draft with the words it is in', () async {
    final store = ComposerDraftStore(db);
    await store.putWithWords('new:', '', [
      file,
      picked([4]),
    ], (_) => r'Ask $Log');
    await waits(r'Ask <$log|Log>', 1, takes: true);
    check(await store.itemsThere('new:', '')).deepEquals([file]);

    // The box has newer words by then: it keeps what was picked in those.
    await store.putWithWords('new:', '', [picked([0])], (_) => r'$Log first');
    await waits(r'Ask <$log|Log>', 2, takes: true);
    check(await store.itemsThere('new:', '')).deepEquals([picked([0])]);
  });

  test("a phone's draft has it in its one text", () async {
    final store = ComposerDraftStore(db);
    const newer =
        r'{"v":1,"text":"$Log first","mentions":[{"start":0,"end":4,'
        '"idType":"M","id":"log","label":"Log","kind":"skill"}]}';
    await store.saveItems('new:', '', [file]);
    await ComposerDraftStore(db).sending(
      '00000000-0000-4000-8000-${'${++ids}'.padLeft(12, '0')}',
      'new:',
      '',
      const SentWords(r'Ask <$log|Log> and <@U:wren|Wren>'),
      takes: true,
    );
    await store.save('new:', '', newer);
    final draft = await store.readAll('new:', '');
    check(draft.text).equals(
      r'{"v":1,"text":"$Log first\n\nAsk $Log and @Wren","mentions":['
      '{"start":0,"end":4,"idType":"M","id":"log","label":"Log","kind":"skill"},'
      '{"start":16,"end":20,"idType":"M","id":"log","label":"Log","kind":"skill"},'
      '{"start":25,"end":30,"idType":"U","id":"wren","label":"Wren","kind":"entity"}]}',
    );
    check(draft.items).deepEquals([file]);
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

  test('so do the open edits of its messages, and no other chat has them', () async {
    for (final id in ['local:kites', 'kites', 'tides']) {
      await storeChat(id);
    }
    final drafts = db.composerDraftsDao;
    Future<void> edit(String chat, String words) => drafts.saveEdits(
      scope: 'chat',
      chatId: chat,
      content: words,
      updatedAt: 1,
    );
    await edit('local:kites', 'Longer tail');
    await edit('tides', 'At seven');
    await drafts.remapDraft('chat', 'local:kites', 'kites');
    check(await drafts.readEdits('chat', 'kites')).equals('Longer tail');
    check(await drafts.readEdits('chat', 'local:kites')).isNull();
    check(await draft('chat', 'kites')).isNull();

    await db.chatsDao.hardDelete('kites');
    await edit('kites', 'Too late');
    check(await drafts.readEdits('chat', 'kites')).isNull();
    check(await drafts.readEdits('chat', 'tides')).equals('At seven');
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
