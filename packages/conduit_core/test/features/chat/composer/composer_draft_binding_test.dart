/// The message box's drafts, without a widget: what is sent, saved and left.
library;

import 'dart:async';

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

  @override
  Future<String?> read(String scope, String chatId) async => rows[chatId];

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

  for (final shown in [true, false]) {
    for (final sent in [true, false]) {
      test('a closing box writes words that failed ${shown ? 'on screen' : 'in '
                    'a chat left'}${sent ? ', after a message,' : ''} only '
          'where nobody wrote since', () async {
        Future<void> closing({required bool newer}) async {
          final (first, other) = newer ? ('tide', 'kiln') : ('reef', 'dune');
          final (next, input2) = (chat(first), _Input());
          final old = ComposerDraftBinding(input2, onFailure: (_, _) {});
          await old.bind(next);
          input2.replacePlainText('Sent');
          await pumpEventQueue();
          if (sent) {
            await old.markSent(next, 'Sent');
            check(store.rows[first]).equals('');
          }
          store.fails.add(first);
          input2.replacePlainText('Old words');
          await pumpEventQueue();
          if (!shown) await old.bind(chat(other));
          // Another write is still out as it closes.
          input2.replacePlainText('More');
          final write = store.held = Completer<void>();
          if (shown) store.fails.add(first);
          await pumpEventQueue();
          final closed = old.dispose();
          await pumpEventQueue();
          store.fails.remove(first);
          if (newer) store.rows[first] = 'Newer words';
          write.completeError(StateError('Synthetic disk failure'));
          await closed;
          check(store.rows[first]).equals(
            newer
                ? 'Newer words'
                : shown
                ? 'More'
                : 'Old words',
          );
        }

        await closing(newer: false);
        await closing(newer: true);
      });
    }
  }
}
