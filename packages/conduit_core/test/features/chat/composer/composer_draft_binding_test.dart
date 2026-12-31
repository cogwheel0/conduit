/// The message box's drafts, without a widget: what is sent, saved and left.
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/draft_input.dart';

/// Keeps the rows in memory; [fails] refuses each write to a chat in it.
final class _Store extends ComposerDraftStore {
  _Store(super.database);

  final rows = <String, String>{};
  final fails = <String>{};

  /// Holds the next write until it is completed, with an error to refuse it.
  Completer<void>? held;

  /// While set, whoever reads a row waits.
  Completer<void>? slow;

  final unreadable = <String>{};

  @override
  Future<String?> read(String scope, String chatId) async {
    await slow?.future;
    return unreadable.contains(chatId)
        ? throw StateError('Synthetic disk failure')
        : rows[chatId];
  }

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) async {
    final held = this.held;
    this.held = null;
    await held?.future;
    final text = content(rows[chatId] ?? '');
    if (fails.contains(chatId)) throw StateError('Synthetic disk failure');
    rows[chatId] = text;
  }

  @override
  Future<void> remap(String scope, String from, String to) async {
    if (rows.remove(from) case final row?) rows[to] = row;
  }

  @override
  Future<void> clearIfUnchanged(
    String scope,
    String chatId,
    String content,
  ) async {
    if (rows[chatId] == content) rows[chatId] = '';
  }

  @override
  Future<void> flush() async {}
}

void main() {
  const words = 'Fold a paper lantern.';
  late AppDatabase database;
  late _Store store;
  late DraftInput input;
  late MessageBoxes boxes;
  late ComposerDraftBinding box;
  late List<bool> failures;
  late int over;

  ComposerDraftContext chat(
    String id, {
    String scope = 'chat',
    bool temporary = false,
  }) => (
    owner: (
      backend: 'account',
      account: 'example',
      principal: 'reader',
      session: null,
    ),
    scope: scope,
    chatId: id,
    store: temporary ? null : store,
    temporary: temporary,
  );

  Future<void> type(String text) async {
    input.replacePlainText(text);
    await pumpEventQueue();
  }

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    store = _Store(database);
    input = DraftInput();
    boxes = MessageBoxes();
    failures = [];
    over = 0;
    box = ComposerDraftBinding(
      input,
      boxes: boxes,
      onFailure: (loading, _) => failures.add(loading),
      onFailureOver: () => over++,
    );
    addTearDown(box.dispose);
  });

  // After the made chat has its id, and before the box hears that the message is
  // stored.
  for (final (left, leave) in <(String, Future<void> Function())>[
    ('another chat is opened', () => box.bind(chat('other'))),
    ('the page is left', () => box.dispose()),
  ]) {
    test('a text sent along is gone from the chat its send made, though $left '
        'before it is stored', () async {
      final origin = chat('', scope: 'new:');
      await box.bind(origin);
      await type(words);
      final edits = box.draftEdits;
      await box.bind(chat('made'), preserveInput: true);
      await box.flush();
      await leave();
      check(store.rows['made']).equals(words);

      await box.markSent(origin, words, edits: edits);
      check(store.rows['made']).equals('');
      check(store.rows[''] ?? '').equals('');
    });
  }

  for (final where in ['before', 'after']) {
    test('words typed again while they are sent, $where the chat is made, are '
        'another draft', () async {
      final origin = chat('', scope: 'new:');
      await box.bind(origin);
      await type(words);
      final edits = box.draftEdits;
      Future<void> typeAgain() async {
        await type('Fold');
        await type(words);
      }

      if (where == 'before') await typeAgain();
      await box.bind(chat('made'), preserveInput: true);
      if (where == 'after') await typeAgain();
      await box.markSent(origin, words, edits: edits);
      await box.bind(chat('other'));
      check(input.text).isEmpty();
      await box.bind(chat('made'));
      check(input.text).equals(words);
      check(store.rows['made']).equals(words);
    });
  }

  for (final again in [false, true]) {
    test(
      'the box closed before a send is taken ${again ? 'leaves the same '
                'words typed again' : 'leaves nothing of what was sent'}',
      () async {
        final here = chat('a');
        await box.bind(here);
        await type(words);
        final edits = box.draftEdits;
        if (again) {
          await type('Fold');
          await type(words);
        }
        await box.dispose();
        check(store.rows['a']).equals(words);
        await box.markSent(here, words, edits: edits);
        check(store.rows['a']).equals(again ? words : '');
      },
    );
  }

  for (final (what, open) in [('open', true), ('left before', false)]) {
    test('messages that were not sent go behind the words of a box $what, '
        'which stores no others over them', () async {
      String draft(String text) =>
          jsonEncode({'v': 1, 'text': text, 'mentions': []});
      String shown() => (jsonDecode(input.text) as Map)['text'] as String;
      await box.bind(chat('a'));
      await type(draft('Half a thought'));
      if (!open) await box.bind(chat('other'));
      final words = boxes.withMessages(store, 'a', store.rows['a']!, [
        'One',
        'Two',
      ]);
      store.rows['a'] = words.row;
      check(input.text).equals(open ? draft('Half a thought') : '');
      words.stored();
      if (!open) {
        check(input.text).isEmpty();
        await box.bind(chat('a'));
      }
      check(shown()).equals('Half a thought\n\nOne\n\nTwo');
      await type(draft('${shown()}!'));
      check(jsonDecode(store.rows['a']!) as Map)['text']
          .equals('Half a thought\n\nOne\n\nTwo!');
    });
  }

  String draft(String text) =>
      jsonEncode({'v': 1, 'text': text, 'mentions': []});
  for (final (what, meanwhile, left) in <(String, Future<void> Function(), String)>[
    (
      'typed',
      () async => input.replacePlainText(draft('Half a thought')),
      'Half a thought\n\nOne',
    ),
    (
      'sent',
      () => box.markSent(chat('a'), draft('Half a'), edits: box.draftEdits),
      'One',
    ),
  ]) {
    test('what is $what while such messages are stored', () async {
      await box.bind(chat('a'));
      await type(draft('Half a'));
      final words = boxes.withMessages(store, 'a', store.rows['a']!, ['One']);
      store.rows['a'] = words.row;
      await meanwhile();
      words.stored();
      await pumpEventQueue();
      for (final now in [input.text, store.rows['a']!]) {
        check((jsonDecode(now) as Map)['text']).equals(left);
      }
    });
  }

  test('a box whose row is read just as such messages are stored has them '
      'once', () async {
    store
      ..rows['a'] = draft('Half a thought')
      ..slow = Completer();
    final bound = box.bind(chat('a'));
    await pumpEventQueue();
    final words = boxes.withMessages(store, 'a', store.rows['a']!, ['One']);
    store.rows['a'] = words.row;
    store.slow!.complete();
    await bound;
    words.stored();
    await pumpEventQueue();
    check((jsonDecode(input.text) as Map)['text'])
        .equals('Half a thought\n\nOne');
  });

  test('such messages take no words another box stored, nor come twice, where '
      'the box here could not store its own', () async {
    String draft(String text) =>
        jsonEncode({'v': 1, 'text': text, 'mentions': []});
    String textOf(String row) => (jsonDecode(row) as Map)['text'] as String;
    await box.bind(chat('a'));
    store.fails.add('a');
    await type(draft('Mine'));
    await box.flush();
    store.fails.clear();
    store.rows['a'] = draft('Theirs');

    final words = boxes.withMessages(store, 'a', store.rows['a']!, ['One']);
    store.rows['a'] = words.row;
    words.stored();
    await box.flush();
    for (final text in [textOf(input.text), textOf(store.rows['a']!)]) {
      check('Mine'.allMatches(text)).length.equals(1);
      check('One'.allMatches(text)).length.equals(1);
    }
    check(store.rows['a']!).contains('Theirs');
  });

  test('what could not be stored, and is edited as such messages are, is there '
      'once with them', () async {
    String draft(String text) =>
        jsonEncode({'v': 1, 'text': text, 'mentions': []});
    String textOf(String row) => (jsonDecode(row) as Map)['text'] as String;
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final real = ComposerDraftStore(db);
    final here = chat('a');
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(id: 'a', title: 'a', createdAt: 1, updatedAt: 1),
        );
    await box.bind((
      owner: here.owner,
      scope: here.scope,
      chatId: here.chatId,
      store: real,
      temporary: false,
    ));
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
      "BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    await type(draft('Mine'));
    await box.flush();
    check(failures).isNotEmpty();
    await db.customStatement('DROP TRIGGER full');

    // Not in the transaction, as a person types.
    final outside = Zone.current;
    late void Function() inBoxes;
    await real.putWithWords('chat', 'a', [], (row) {
      final words = boxes.withMessages(real, 'a', row, ['One']);
      inBoxes = words.stored;
      outside.run(() => input.replacePlainText(draft('Mine!')));
      return words.row;
    }, stored: () => inBoxes());
    await pumpEventQueue();
    await box.flush();
    check(textOf(input.text)).equals('Mine!\n\nOne');
    final row = uncoverDraft((await real.read('chat', 'a'))!);
    check(textOf(row.shown)).equals('Mine!\n\nOne');
    check(row.covered).isNull();
  });

  test('a draft that is stored with such messages is no longer one that could '
      'not be', () async {
    String draft(String text) =>
        jsonEncode({'v': 1, 'text': text, 'mentions': []});
    await box.bind(chat('a'));
    store.fails.add('a');
    await type(draft('Mine'));
    check(failures).isNotEmpty();
    store.fails.clear();
    final words = boxes.withMessages(store, 'a', '', ['One']);
    store.rows['a'] = words.row;
    check(over).equals(0);
    words.stored();
    check(over).equals(1);
  });

  test("such messages are stored with one box's words, and another's that could "
      'not be are still to be', () async {
    String draft(String text) =>
        jsonEncode({'v': 1, 'text': text, 'mentions': []});
    final otherInput = DraftInput();
    final other = ComposerDraftBinding(
      otherInput,
      boxes: boxes,
      onFailure: (_, _) {},
    );
    addTearDown(other.dispose);
    await box.bind(chat('a'));
    await other.bind(chat('a'));
    store.fails.add('a');
    await type(draft('Mine'));
    otherInput.replacePlainText(draft('Theirs'));
    await pumpEventQueue();
    store.fails.clear();
    final words = boxes.withMessages(store, 'a', '', ['One']);
    store.rows['a'] = words.row;
    words.stored();
    await other.flush();
    check(store.rows['a']!)
      ..contains('Mine')
      ..contains('Theirs');
  });

  for (final (what, covered) in [
    ('over what a text put in covers', 'Underneath'),
    ('over plain words', null),
  ]) {
    test('words that come back once their box is gone are $what', () async {
      await box.bind(chat('a'));
      await type(draft('Which shelf?'));
      box.emptyFor(1);
      await box.dispose();
      store.rows['a'] = covered == null
          ? draft('Newer')
          : coverDraft(draft('Newer'), (
              draft: draft(covered),
              since: DateTime.utc(2026),
            ));

      await box.giveBack(chat('a'), draft('Which shelf?'));

      final stored = uncoverDraft(store.rows['a']!);
      check(stored.shown).equals(draft('Which shelf?\n\nNewer'));
      check(
        stored.covered?.draft,
      ).equals(covered == null ? null : draft(covered));
    });
  }

  test('words that come back reach the box that shows their draft now, and its '
      'next letter keeps them', () async {
    await box.bind(chat('a'));
    await type(draft('Which shelf?'));
    box.emptyFor(1);
    await box.dispose();
    final later = DraftInput();
    final second = ComposerDraftBinding(
      later,
      boxes: boxes,
      onFailure: (_, _) {},
    );
    addTearDown(second.dispose);
    await second.bind(chat('a'));

    await box.giveBack(chat('a'), draft('Which shelf?'));
    check(later.text).equals(draft('Which shelf?'));
    later.replacePlainText(draft('Which shelf? And'));
    await second.flush();
    check(store.rows['a']).equals(draft('Which shelf? And'));
  });

  test('a saved temporary chat keeps its words, and stores them under its new '
      'id', () async {
    await box.bind(chat('local:tide', temporary: true));
    await type('Half a thought');
    await box.bind(chat('stored'), remapped: true);
    check(input.text).equals('Half a thought');
    check(store.rows['stored']).equals('Half a thought');
    await type('Half a thought more');
    check(store.rows['stored']).equals('Half a thought more');
    check(failures).isEmpty();
  });

  final refused = draftWithMessages('', [words]);
  final mine = draftWithMessages('', ['Mine']);
  for (final (what, from, now) in [
    ('a temporary new chat, while an ordinary one is open,', true, false),
    ('an ordinary new chat, while a temporary one is open,', false, true),
  ]) {
    test('a refused message of $what is in its own draft again', () async {
      ComposerDraftContext newChat({required bool temporary}) =>
          chat('', scope: 'new:', temporary: temporary);
      await box.bind(newChat(temporary: from));
      await type(refused);
      box.emptyFor(1);
      await box.bind(newChat(temporary: now));
      await type(mine);

      await box.giveBack(newChat(temporary: from), refused);
      await box.flush();
      check(input.text).equals(mine);
      check(store.rows['']).equals(from ? mine : refused);
      // What a box shows goes along from one kind of new chat to the other.
      await box.bind(chat('other'));
      await box.bind(newChat(temporary: from));
      check(input.text).equals(refused);
    });
  }

  test(
    'a refused message goes back to the draft of its own storage, and to the '
    'box that shows it',
    () async {
      final origin = chat('', scope: 'new:');
      await box.bind(origin);
      await type(refused);
      box.emptyFor(1);
      final elsewhere = _Store(database);
      await box.bind((
        owner: origin.owner,
        scope: origin.scope,
        chatId: origin.chatId,
        store: elsewhere,
        temporary: false,
      ));
      final input2 = DraftInput();
      final box2 = ComposerDraftBinding(
        input2,
        boxes: boxes,
        onFailure: (_, _) {},
      );
      addTearDown(box2.dispose);
      await box2.bind(origin);

      await box.giveBack(origin, refused);
      check(input.text).isEmpty();
      check(input2.text).equals(refused);
      check(store.rows['']).equals(refused);
      check(elsewhere.rows['']).isNull();
    },
  );

  for (final (what, next) in <(String, Future<void> Function())>[
    ('another chat is opened', () => box.bind(chat('third'))),
    ('the box is closed', () => box.dispose()),
    ('what is in the box is flushed', () => box.flush()),
  ]) {
    test(
      'words of a temporary chat saved after it was left, which could not be '
      'written, are written when $what',
      () async {
        await box.bind(chat('local:tide', temporary: true));
        await type('Half a thought');
        await box.bind(chat('other'));
        store.fails.add('stored');
        await boxes.savedAside('local:tide', chat('stored'));
        check(store.rows['stored']).isNull();
        store.fails.clear();
        await next();
        await pumpEventQueue();
        check(store.rows['stored']).equals('Half a thought');
      },
    );
  }

  test(
    'words left in another chat whose write is on its way as the box closes, '
    'and fails then, are written after all',
    () async {
      await box.bind(chat('local:tide', temporary: true));
      await type('Half a thought');
      await box.bind(chat('other'));
      final write = store.held = Completer<void>();
      final aside = boxes.savedAside('local:tide', chat('stored'));
      final closed = box.dispose();
      await pumpEventQueue();
      check(store.rows['stored']).isNull();
      write.completeError(StateError('Synthetic disk failure'));
      await (aside, closed).wait;
      check(store.rows['stored']).equals('Half a thought');
    },
  );

  test('words on screen whose write is on its way as the box closes, and fails '
      'then, are written after all', () async {
    await box.bind(chat('tide'));
    final write = store.held = Completer<void>();
    await type('Half a thought');
    final closed = box.dispose();
    await pumpEventQueue();
    write.completeError(StateError('Synthetic disk failure'));
    await closed;
    check(store.rows['tide']).equals('Half a thought');
  });

  group('words that failed, tried again where another box stored since,', () {
    String draft(String text) => jsonEncode({'v': 1, 'text': text});
    String text(String? stored) => switch (stored) {
      null || '' => '',
      _ => (jsonDecode(stored) as Map)['text'] as String,
    };
    (String, String) held(String id) {
      final (:shown, :covered) = uncoverDraft(store.rows[id] ?? '');
      return (text(shown), text(covered?.draft));
    }

    late ComposerDraftContext here;
    Future<void> fail(String words) async {
      store.fails.add(here.chatId);
      await type(draft(words));
      store.fails.clear();
    }

    setUp(() => here = chat('tide'));

    for (final (what, again) in <(String, Future<void> Function())>[
      ('the chat is left', () => box.bind(chat('kiln'))),
      ('the box is flushed', () => box.flush()),
      ('the box is closed', () => box.dispose()),
      ('the caret moves', () => type(input.text)),
    ]) {
      test('are kept with those as $what', () async {
        await box.bind(here);
        await fail('Old words');
        store.rows['tide'] = draft('Newer words');
        await again();
        await pumpEventQueue();
        check(held('tide')).equals(('Old words', 'Newer words'));
      });
    }

    test('are written alone without any, also after a message', () async {
      await box.bind(here);
      await type(draft('Sent'));
      await box.markSent(here, draft('Sent'));
      await fail('Old words');
      await box.flush();
      check(held('tide')).equals(('Old words', ''));
    });

    for (final (what, newer) in [
      ('with those', 'Newer words'),
      ('alone without any', ''),
    ]) {
      test('or whose new id could not be read, are kept $what as the chat is '
          'moved', () async {
        await box.bind(here);
        await type(draft('Old words'));
        store.unreadable.add('stored');
        await box.bind(chat('stored'), remapped: true);
        if (newer.isNotEmpty) store.rows['stored'] = draft(newer);
        await type(draft('Old words, and more'));
        check(held('stored')).equals(('Old words, and more', newer));
      });
    }

    test('are kept with those from a chat left before', () async {
      await box.bind(here);
      store.fails.add('tide');
      await type(draft('Old words'));
      await box.bind(chat('kiln'));
      store
        ..fails.clear()
        ..rows['tide'] = draft('Newer words');
      await box.flush();
      check(held('tide')).equals(('Old words', 'Newer words'));
    });

    test('are on screen as the chat is opened again, and typing on keeps '
        'both', () async {
      await box.bind(here);
      await fail('Old words');
      store.rows['tide'] = draft('Newer words');
      await box.bind(chat('kiln'));
      await box.bind(here);
      check(text(input.text)).equals('Old words');
      await type(draft('Old words, and more'));
      check(held('tide')).equals(('Old words, and more', 'Newer words'));
      await type('');
      check(text(input.text)).equals('Newer words');
    });

    for (final (what, row) in [
      ('says the same', draft('Old words')),
      ('ends with them', draft('Newer words\nOld words')),
      (
        'has them under others',
        coverDraft(draft('Put in'), (
          draft: draft('Old words'),
          since: DateTime(2026),
        )),
      ),
    ]) {
      test('are not there twice where the row $what', () async {
        await box.bind(here);
        await fail('Old words');
        store.rows['tide'] = row;
        await box.flush();
        check(store.rows['tide']).equals(row);
      });
    }

    for (final (what, words) in [
      ('only ends in the same letters', 'words'),
      ('has no draft under it and they say null', 'null'),
    ]) {
      test('are kept where the row $what', () async {
        await box.bind(here);
        await fail(words);
        store.rows['tide'] = draft('Newer words');
        await box.flush();
        check(held('tide')).equals((words, 'Newer words'));
      });
    }

    test('are kept where the row names another by the same name', () async {
      String naming(String id) => jsonEncode({
        'v': 1,
        'text': '@wren',
        'mentions': [
          {'start': 0, 'end': 5, 'id': id},
        ],
      });
      await box.bind(here);
      store.fails.add('tide');
      await type(naming('one'));
      store
        ..fails.clear()
        ..rows['tide'] = naming('other');
      await box.flush();
      final (:shown, :covered) = uncoverDraft(store.rows['tide']!);
      check((shown, covered?.draft)).equals((naming('one'), naming('other')));
    });

    test('are kept without the draft under them twice', () async {
      final under = (draft: draft('Beneath'), since: DateTime(2026));
      store.rows['tide'] = coverDraft(draft('Put in'), under);
      await box.bind(here);
      await fail('Old words');
      store.rows['tide'] = coverDraft(draft('Newer words'), under);
      await box.flush();
      check(held('tide')).equals(('Old words', 'Beneath\nNewer words'));
    });
  });
}
