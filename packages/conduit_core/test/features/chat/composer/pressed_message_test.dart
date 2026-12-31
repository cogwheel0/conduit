import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sent_words.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/draft_input.dart';

final class _ClosingStore extends ComposerDraftStore {
  _ClosingStore(super.database, {super.going});

  bool closed = false;

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) => closed
      ? Future.error(StateError('Closed'))
      : super.saveOver(scope, chatId, content, instead: instead);
}

/// Whose record a press of Send is, and when it may go.
void main() {
  late AppDatabase db;
  late ComposerDraftStore store;
  late SentMessages messages;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    for (final id in ['chat-a', 'chat-b']) {
      await db.chatsDao.upsertEnvelopeStub(
        id: id,
        title: 'Tides',
        createdAt: 1,
        updatedAt: 1,
      );
    }
    store = ComposerDraftStore(db);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    messages = container.read(sentMessagesProvider);
  });

  Future<PressedMessage> press(String chatId, String words) async {
    final ComposerDraftContext from = (
      owner: (backend: 'account', account: 'a', principal: 'p', session: null),
      scope: 'chat',
      chatId: chatId,
      store: store,
      temporary: false,
    );
    final record = messages.keep(
      from,
      words,
      model: StoredComposerModel.undecided,
      boxTakesBack: true,
    );
    await record!.stored;
    return PressedMessage(record);
  }

  /// The draft as an app started now has it.
  Future<String> started(String chatId) async =>
      await ComposerDraftStore(db).read('chat', chatId) ?? '';

  test('a send takes the record of its own press alone, and once', () async {
    final a = await press('chat-a', 'Steer to the reeds');
    final b = await press('chat-b', 'Which shelf?');
    await b.during(() async {
      check(PressedMessage.take()).identicalTo(b.record);
    });
    await a.during(() async {
      await null;
      check(PressedMessage.take()).identicalTo(a.record);
      // Whatever else is sent on the way.
      check(PressedMessage.take()).isNull();
    });
    check(PressedMessage.take()).isNull();
  });

  test('a record goes in the step in which the draft has its words, not '
      'before', () async {
    final pressed = await press('chat-a', 'Which shelf?');
    final instead = pressed.record!.backToDraft();
    check(await db.keepsSentWords('chat', 'chat-a')).isTrue();

    await check(
      store.saveOver(
        'chat',
        'chat-a',
        (_) => throw StateError('The disk is full.'),
        instead: instead,
      ),
    ).throws<StateError>();
    check(await db.keepsSentWords('chat', 'chat-a')).isTrue();

    await store.saveOver(
      'chat',
      'chat-a',
      (row) => draftWithAbove(row, draftWithMessages('', ['Which shelf?'])),
      instead: instead,
    );
    check(await db.keepsSentWords('chat', 'chat-a')).isFalse();
    check('Which shelf?'.allMatches(await started('chat-a'))).length.equals(1);
  });

  test(
    'an app that ends before that has the words in the draft, once',
    () async {
      final pressed = await press('chat-a', 'Which shelf?');
      pressed.record!.backToDraft();

      check('Which shelf?'.allMatches(await started('chat-a'))).length
          .equals(1);
      check('Which shelf?'.allMatches(await started('chat-a'))).length
          .equals(1);
    },
  );

  for (final (how, anew) in [
    ('its box is gone', false),
    ('its account is opened anew', true),
  ]) {
    test('words that could not be stored as they came back are in the draft, '
        'once, when $how', () async {
      final going = <String>{};
      final first = _ClosingStore(db, going: going);
      final input = DraftInput();
      final box = ComposerDraftBinding(input, onFailure: (_, _) {});
      addTearDown(box.dispose);
      ComposerDraftContext chat(ComposerDraftStore store, Object? session) => (
        owner: (
          backend: 'account',
          account: 'a',
          principal: 'p',
          session: session,
        ),
        scope: 'chat',
        chatId: 'chat-a',
        store: store,
        temporary: false,
      );
      final from = chat(first, 1);
      await box.bind(from);
      final record = messages.keep(
        from,
        'Which shelf?',
        model: StoredComposerModel.undecided,
        boxTakesBack: true,
      )!;
      await record.stored;
      await db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
        "BEGIN SELECT RAISE(ABORT, 'The disk is full.'); END",
      );
      await box.giveBack(
        from,
        draftWithMessages('', ['Which shelf?']),
        pressed: PressedMessage(record),
      );
      check(input.text).contains('Which shelf?');
      check(await db.keepsSentWords('chat', 'chat-a')).isTrue();
      check(going).isNotEmpty();
      // The first store is closed for good.
      first.closed = true;
      if (!anew) await box.dispose();
      await db.customStatement('DROP TRIGGER full');
      if (anew) {
        await box.bind(chat(ComposerDraftStore(db, going: going), 2));
        check('Which shelf?'.allMatches(input.text)).length.equals(1);
      }

      final read = await ComposerDraftStore(
        db,
        going: going,
      ).read('chat', 'chat-a');
      check('Which shelf?'.allMatches(read ?? '')).length.equals(1);
      check(going).isEmpty();
    });
  }

  test('words that no box takes back and that could not be stored are in the '
      'draft when it is read next', () async {
    final pressed = await press('chat-a', 'Which shelf?');
    final box = ComposerDraftBinding(DraftInput(), onFailure: (_, _) {});
    await box.dispose();
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
      "BEGIN SELECT RAISE(ABORT, 'The disk is full.'); END",
    );
    await check(
      box.giveBack(
        (
          owner: (
            backend: 'account',
            account: 'a',
            principal: 'p',
            session: null,
          ),
          scope: 'chat',
          chatId: 'chat-a',
          store: store,
          temporary: false,
        ),
        draftWithMessages('', ['Which shelf?']),
        pressed: pressed,
      ),
    ).throws<Object>();
    await db.customStatement('DROP TRIGGER full');
    check('Which shelf?'.allMatches(await store.read('chat', 'chat-a') ?? ''))
        .length
        .equals(1);
  });
}
