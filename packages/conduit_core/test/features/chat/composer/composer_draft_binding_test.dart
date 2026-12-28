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

/// Keeps the rows in memory; [fails] refuses each write to a chat in it.
final class _Store extends ComposerDraftStore {
  _Store(super.database);

  final rows = <String, String>{};
  final fails = <String>{};

  /// Holds the next write until it is completed, with an error to refuse it.
  Completer<void>? held;

  final unreadable = <String>{};

  @override
  Future<String?> read(String scope, String chatId) async =>
      unreadable.contains(chatId)
      ? throw StateError('Synthetic disk failure')
      : rows[chatId];

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content,
  ) async {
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

final class _Input implements ComposerDraftInput {
  String text = '';
  final _listeners = <void Function()>[];

  @override
  String snapshotDraft() => text;

  @override
  bool restoreDraft(String snapshot) {
    replacePlainText(snapshot);
    return true;
  }

  @override
  void replacePlainText(String words) {
    text = words;
    for (final listener in [..._listeners]) {
      listener();
    }
  }

  @override
  void addListener(void Function() listener) => _listeners.add(listener);

  @override
  void removeListener(void Function() listener) => _listeners.remove(listener);
}

void main() {
  const words = 'Fold a paper lantern.';
  late _Store store;
  late _Input input;
  late MessageBoxes boxes;
  late ComposerDraftBinding box;
  late List<bool> failures;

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
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    store = _Store(database);
    input = _Input();
    boxes = MessageBoxes();
    failures = [];
    box = ComposerDraftBinding(
      input,
      boxes: boxes,
      onFailure: (loading, _) => failures.add(loading),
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
