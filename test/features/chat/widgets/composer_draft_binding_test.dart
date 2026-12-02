import 'dart:async';

import 'package:conduit/features/chat/controllers/composer_draft_binding.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/chat/widgets/mention_text_controller.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/composer_drafts_dao.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Store extends ComposerDraftStore {
  _Store(super.database);

  final values = <String, String>{};
  final aliases = <String, String>{};
  Completer<String?>? pendingRead;
  Completer<void>? pendingClear;
  bool failRead = false;
  bool failWrite = false;

  @override
  Future<String> resolveChatId(String scope, String chatId) async =>
      aliases[chatId] ?? chatId;

  @override
  Future<String?> read(
    String scope,
    String chatId, {
    String? Function(String? draft, String words)? joinRecovered,
    Object? writer,
  }) async {
    if (failRead) throw StateError('Synthetic disk failure');
    return pendingRead?.future ?? values[chatId];
  }

  @override
  Future<String> save(
    String scope,
    String chatId,
    String content, {
    bool takesRecovered = false,
    Object? writer,
  }) async {
    if (failWrite) throw StateError('Synthetic disk failure');
    values[chatId] = content;
    return content;
  }

  @override
  Future<void> remap(String scope, String from, String to) async {
    if (values.containsKey(from)) values[to] = values.remove(from)!;
  }

  @override
  Future<void> clearIfUnchanged(
    String scope,
    String chatId,
    String content,
  ) async {
    await pendingClear?.future;
    if (values[chatId] == content) values[chatId] = '';
  }

  @override
  Future<void> flush() async {}
}

/// The real store, its reads held until [gate] opens ([readStarted] says
/// one began).
class _HeldStore extends ComposerDraftStore {
  _HeldStore(super.database, this.gate);

  final Completer<void> gate;
  final readStarted = Completer<void>();

  @override
  Future<String?> read(
    String scope,
    String chatId, {
    String? Function(String? draft, String words)? joinRecovered,
    Object? writer,
  }) async {
    if (!readStarted.isCompleted) readStarted.complete();
    await gate.future;
    return super.read(
      scope,
      chatId,
      joinRecovered: joinRecovered,
      writer: writer,
    );
  }
}

/// The real store, its saves that take given-back words held until [gate]
/// opens ([started] says one began).
class _SlowTakeStore extends ComposerDraftStore {
  _SlowTakeStore(super.database);

  final started = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<String> save(
    String scope,
    String chatId,
    String content, {
    bool takesRecovered = false,
    Object? writer,
  }) async {
    if (takesRecovered) {
      if (!started.isCompleted) started.complete();
      await gate.future;
    }
    return super.save(
      scope,
      chatId,
      content,
      takesRecovered: takesRecovered,
      writer: writer,
    );
  }
}

/// The real store, whose first save that takes given-back words fails.
class _FailFirstTakeStore extends ComposerDraftStore {
  _FailFirstTakeStore(super.database);

  bool failed = false;

  @override
  Future<String> save(
    String scope,
    String chatId,
    String content, {
    bool takesRecovered = false,
    Object? writer,
  }) async {
    if (takesRecovered && !failed) {
      failed = true;
      throw StateError('Synthetic disk failure');
    }
    return super.save(
      scope,
      chatId,
      content,
      takesRecovered: takesRecovered,
      writer: writer,
    );
  }
}

String snapshot(String text) {
  final controller = MentionTextEditingController(text: text);
  final value = controller.snapshotDraft();
  controller.dispose();
  return value;
}

Future<void> tick() => Future<void>.delayed(Duration.zero);

void main() {
  late AppDatabase database;
  late _Store store;
  late MentionTextEditingController controller;
  late ComposerDraftBinding binding;
  late List<({bool loading, void Function() retry})> failures;

  ComposerDraftContext context(
    String id, {
    String account = 'example',
    _Store? storage,
    bool available = true,
    bool temporary = false,
    Object? session,
  }) => (
    owner: (
      backend: 'account',
      account: account,
      principal: 'reader',
      session: session,
    ),
    scope: 'chat',
    chatId: id,
    store: available && !temporary ? storage ?? store : null,
    temporary: temporary,
  );

  Future<List<String>> recovered() async => [
    for (final row in await database.select(database.composerDrafts).get())
      if (row.scope == ComposerDraftsDao.recoveredChatScope) row.content,
  ];

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    store = _Store(database);
    controller = MentionTextEditingController();
    failures = [];
    binding = ComposerDraftBinding(
      controller,
      onFailure: (loading, retry) {
        failures.add((loading: loading, retry: retry));
      },
    );
  });

  tearDown(() async {
    await binding.dispose();
    controller.dispose();
    await database.close();
  });

  test(
    'sending an untouched restored new-chat draft removes its original row',
    () async {
      final origin = (
        owner: context('a').owner,
        scope: 'new:project',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      store.values[''] = snapshot('Fold a paper lantern.');
      await binding.bind(origin);
      final sent = controller.snapshotDraft();
      await binding.bind(context('created-chat'), preserveInput: true);
      await binding.markSent(origin, sent);
      expect(store.values[''], '');
    },
  );

  test(
    'a committed send retires its draft after the editor is disposed',
    () async {
      final origin = context('a');
      store.values['a'] = snapshot('Fold a paper lantern.');
      await binding.bind(origin);
      final sent = controller.snapshotDraft();
      await binding.dispose();
      await binding.markSent(origin, sent);
      expect(store.values['a'], '');
    },
  );

  test('a disposed editor cannot clear a newer stored draft', () async {
    final origin = context('a');
    store.values['a'] = snapshot('Fold a paper lantern.');
    await binding.bind(origin);
    final sent = controller.snapshotDraft();
    await binding.dispose();
    store.values['a'] = snapshot('A newer paper lantern.');
    await binding.markSent(origin, sent);
    expect(store.values['a'], snapshot('A newer paper lantern.'));
  });

  test('late dictation stays with its original chat and preserves the visible input', () async {
    final origin = context('a');
    await binding.bind(origin);
    controller.text = 'First input';
    await tick();
    final expected = controller.snapshotDraft();
    await binding.bind(context('b'));
    controller.text = 'Second input';
    await tick();
    expect(
      await binding.applyDictation(
        origin,
        expected,
        snapshot('First input spoken words'),
      ),
      isTrue,
    );
    expect(controller.text, 'Second input');
    await binding.bind(origin);
    expect(controller.text, 'First input spoken words');
  });

  test(
    'dictation follows the owning database alias after a chat remap',
    () async {
      final origin = context('local-a');
      await binding.bind(origin);
      controller.text = 'Keep this input';
      await tick();
      final expected = controller.snapshotDraft();
      store.aliases['local-a'] = 'server-a';
      store.values['server-a'] = expected;
      await binding.bind(context('server-a'));
      expect(
        await binding.applyDictation(
          origin,
          expected,
          snapshot('Keep this input with spoken words'),
        ),
        isTrue,
      );
      expect(controller.text, 'Keep this input with spoken words');
      expect(store.values['server-a'], controller.snapshotDraft());
    },
  );

  test('a newer edit wins over a late dictation result', () async {
    final origin = context('a');
    await binding.bind(origin);
    final expected = controller.snapshotDraft();
    controller.text = 'A newer typed edit';
    await tick();
    expect(
      await binding.applyDictation(origin, expected, snapshot('Spoken words')),
      isFalse,
    );
    expect(controller.text, 'A newer typed edit');
  });

  test('words the sync gave back open below the draft, its mentions kept, '
      'once', () async {
    final stored = ComposerDraftStore(database);
    ComposerDraftContext chat(String id) => (
      owner: context(id).owner,
      scope: 'chat',
      chatId: id,
      store: stored,
      temporary: false,
    );
    for (final id in ['birch', 'cedar']) {
      await database
          .into(database.chats)
          .insert(
            ChatsCompanion.insert(
              id: id,
              title: 'Garden $id',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
    }
    // A draft holding a mention, and none.
    final typed = MentionTextEditingController(text: '@Kestrel check the soil')
      ..addMention(0, 8, id: 'kestrel', label: 'Kestrel');
    await stored.save('chat', 'birch', typed.snapshotDraft());
    typed.dispose();
    for (final id in ['birch', 'cedar']) {
      await database.composerDraftsDao.appendRecovered(id, 'And the basil?');
    }

    await binding.bind(chat('birch'));
    expect(controller.text, '@Kestrel check the soil\n\nAnd the basil?');
    expect(controller.toWireFormat(), startsWith('<@M:kestrel|Kestrel>'));
    await binding.bind(chat('cedar'));
    expect(controller.text, 'And the basil?');

    // Taken in, they no longer wait; opened again from storage: once.
    expect(await recovered(), isEmpty);
    final again = MentionTextEditingController();
    final second = ComposerDraftBinding(again, onFailure: (_, _) {});
    await second.bind(chat('birch'));
    expect(again.text, '@Kestrel check the soil\n\nAnd the basil?');
    await second.dispose();
    again.dispose();
    expect(failures, isEmpty);
  });

  test('words the sync gave back wait while typing came before the read, '
      'and open below that typing next time, once', () async {
    final gate = Completer<void>();
    final held = _HeldStore(database, gate);
    ComposerDraftContext chat(ComposerDraftStore stored) => (
      owner: context('birch').owner,
      scope: 'chat',
      chatId: 'birch',
      store: stored,
      temporary: false,
    );
    await database
        .into(database.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'birch',
            title: 'Garden birch',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    await database.composerDraftsDao.appendRecovered('birch', 'And the basil?');

    final opening = binding.bind(chat(held));
    await held.readStarted.future;
    controller.text = 'Typed first';
    gate.complete();
    await opening;

    expect(controller.text, 'Typed first');
    expect(await recovered(), ['And the basil?']);
    final again = MentionTextEditingController();
    final second = ComposerDraftBinding(again, onFailure: (_, _) {});
    await second.bind(chat(ComposerDraftStore(database)));
    expect(again.text, 'Typed first\n\nAnd the basil?');
    expect(await recovered(), isEmpty);
    await second.dispose();
    again.dispose();
  });

  test('another chat opened while given-back words are saved keeps its own '
      'draft, and so does the first', () async {
    final stored = _SlowTakeStore(database);
    ComposerDraftContext chat(String id) => (
      owner: context(id).owner,
      scope: 'chat',
      chatId: id,
      store: stored,
      temporary: false,
    );
    for (final id in ['birch', 'cedar']) {
      await database
          .into(database.chats)
          .insert(
            ChatsCompanion.insert(
              id: id,
              title: 'Garden $id',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
    }
    await stored.save('chat', 'cedar', snapshot('Check the clay pot.'));
    await database.composerDraftsDao.appendRecovered('birch', 'And the basil?');

    final opening = binding.bind(chat('birch'));
    await stored.started.future;
    final switching = binding.bind(chat('cedar'));
    stored.gate.complete();
    await opening;
    await switching;
    expect(controller.text, 'Check the clay pot.');

    await binding.bind(chat('birch'));
    expect(controller.text, 'And the basil?');
  });

  test('a chat reopened from the input\'s own copy shows words given back '
      'meanwhile below that copy, its mention kept, and takes them', () async {
    final stored = ComposerDraftStore(database);
    ComposerDraftContext chat(String id) => (
      owner: context(id).owner,
      scope: 'chat',
      chatId: id,
      store: stored,
      temporary: false,
    );
    for (final id in ['birch', 'cedar']) {
      await database
          .into(database.chats)
          .insert(
            ChatsCompanion.insert(
              id: id,
              title: 'Garden $id',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
    }
    await binding.bind(chat('birch'));
    controller.text = '@Kestrel check the soil';
    controller.addMention(0, 8, id: 'kestrel', label: 'Kestrel');
    await binding.flush();
    await binding.bind(chat('cedar'));
    await database.composerDraftsDao.appendRecovered('birch', 'And the basil?');

    await binding.bind(chat('birch'));

    expect(controller.text, '@Kestrel check the soil\n\nAnd the basil?');
    expect(controller.toWireFormat(), startsWith('<@M:kestrel|Kestrel>'));
    expect(await recovered(), isEmpty);
  });

  test('given-back words whose first save failed are taken by the next one, '
      'and read once', () async {
    final stored = _FailFirstTakeStore(database);
    ComposerDraftContext chat(ComposerDraftStore store) => (
      owner: context('birch').owner,
      scope: 'chat',
      chatId: 'birch',
      store: store,
      temporary: false,
    );
    await database
        .into(database.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'birch',
            title: 'Garden birch',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    await database.composerDraftsDao.appendRecovered('birch', 'And the basil?');
    await binding.bind(chat(stored));
    expect(stored.failed, isTrue);
    expect(await recovered(), ['And the basil?']);

    // A save whose text no longer holds them leaves them waiting.
    controller.text = 'Thinly.';
    await binding.flush();
    expect(await recovered(), ['And the basil?']);

    controller.text = 'And the basil? Thinly.';
    await binding.flush();

    expect(await recovered(), isEmpty);
    final again = MentionTextEditingController();
    final second = ComposerDraftBinding(again, onFailure: (_, _) {});
    await second.bind(chat(ComposerDraftStore(database)));
    expect(again.text, 'And the basil? Thinly.');
    await second.dispose();
    again.dispose();
  });

  test('chat and account switches restore only their own input', () async {
    final secondAccount = _Store(database);
    await binding.bind(context('birch'));
    controller.text = 'Bring the blue watering can.';
    await tick();
    await binding.bind(context('cedar'));
    expect(controller.text, isEmpty);
    controller.text = 'Check the clay pot.';
    await tick();
    await binding.bind(context('birch'));
    expect(controller.text, 'Bring the blue watering can.');
    await binding.bind(
      context('birch', account: 'other', storage: secondAccount),
    );
    expect(controller.text, isEmpty);
    controller.text = 'A different unsent note';
    await tick();
    await binding.bind(context('cedar'));
    expect(controller.text, 'Check the clay pot.');
    expect(failures, isEmpty);
  });

  test(
    'ephemeral input is cleared for a different API or authentication session',
    () async {
      final api = Object();
      final epoch = Object();
      ComposerDraftContext ephemeral(Object currentApi, Object currentEpoch) =>
          ephemeralComposerDraftContext(
            scope: 'channel',
            chatId: 'paper-room',
            session: (currentApi, currentEpoch),
          );
      await binding.bind(ephemeral(api, epoch));
      controller.text = 'Fold three blue paper circles.';
      await tick();
      final nextApi = Object();
      await binding.bind(ephemeral(nextApi, epoch));
      expect(controller.text, isEmpty);
      controller.text = 'Arrange four amber tiles.';
      await tick();
      await binding.bind(ephemeral(nextApi, Object()));
      expect(controller.text, isEmpty);
      expect(failures, isEmpty);
    },
  );

  test('a late read cannot replace another chat', () async {
    final delayed = Completer<String?>();
    store.pendingRead = delayed;
    final first = binding.bind(context('birch'));
    await tick();
    store.pendingRead = null;
    store.values['cedar'] = snapshot('Cedar input');
    await binding.bind(context('cedar'));
    delayed.complete(snapshot('Birch input'));
    await first;
    expect(controller.text, 'Cedar input');
  });

  test(
    'typing while restoration is pending wins over the saved text',
    () async {
      final delayed = Completer<String?>();
      store.pendingRead = delayed;
      final load = binding.bind(context('birch'));
      await tick();
      controller.text = 'A new edit';
      await tick();
      delayed.complete(snapshot('An older edit'));
      await load;
      expect(controller.text, 'A new edit');
      expect(store.values['birch'], snapshot('A new edit'));
    },
  );

  test(
    'an explicit prefill wins and a cleared sent input stays cleared',
    () async {
      store.values['birch'] = snapshot('An earlier draft');
      controller.text = 'Inserted prefill';
      await binding.bind(context('birch'));
      expect(controller.text, 'Inserted prefill');
      controller.clear();
      await tick();
      await binding.bind(context('cedar'));
      await binding.bind(context('birch'));
      expect(controller.text, isEmpty);
      expect(store.values['birch'], '');
    },
  );

  test('storage becoming available loads an untouched input', () async {
    store.values['birch'] = snapshot('Previously saved');
    await binding.bind(context('birch', available: false));
    await binding.bind(context('birch'));
    expect(controller.text, 'Previously saved');
  });

  test(
    'storage becoming available keeps an edit made while unavailable',
    () async {
      store.values['birch'] = snapshot('Previously saved');
      await binding.bind(context('birch', available: false));
      controller.text = 'Edited while loading';
      await tick();
      await binding.bind(context('birch'));
      expect(controller.text, 'Edited while loading');
      expect(store.values['birch'], snapshot('Edited while loading'));
    },
  );

  test('a failed read is never overwritten and can be retried', () async {
    store.values['birch'] = snapshot('Saved input');
    store.failRead = true;
    await binding.bind(context('birch'));
    await binding.flush();
    expect(store.values['birch'], snapshot('Saved input'));
    expect(failures.single.loading, isTrue);
    store.failRead = false;
    failures.single.retry();
    await tick();
    expect(controller.text, 'Saved input');
  });

  test(
    'write retry saves the latest edit and does not expose the error',
    () async {
      await binding.bind(context('birch'));
      store.failWrite = true;
      controller.text = 'First edit';
      await tick();
      controller.text = 'Latest edit';
      await tick();
      expect(failures, hasLength(1));
      expect(failures.single.loading, isFalse);
      store.failWrite = false;
      failures.single.retry();
      await tick();
      expect(store.values['birch'], snapshot('Latest edit'));
    },
  );

  test(
    'temporary mode clears disk but retains isolated in-memory inputs',
    () async {
      await binding.bind(context('birch'));
      controller.text = 'An input';
      await tick();
      await binding.bind(context('birch', temporary: true));
      expect(store.values['birch'], '');
      controller.text = 'Ephemeral text';
      await tick();
      await binding.bind(context('cedar', temporary: true));
      expect(controller.text, isEmpty);
      await binding.bind(context('birch', temporary: true));
      expect(controller.text, 'Ephemeral text');
      expect(store.values['birch'], '');
    },
  );

  test('dispose during a pending read cannot mutate the input', () async {
    final delayed = Completer<String?>();
    store.pendingRead = delayed;
    final load = binding.bind(context('birch'));
    await tick();
    await binding.dispose();
    delayed.complete(snapshot('Late text'));
    await load;
    expect(controller.text, isEmpty);
  });
  test(
    'a prepared comparison keeps its input through a new stored identity',
    () async {
      final origin = (
        owner: context('birch').owner,
        scope: 'new:',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      await binding.bind(origin);
      controller.text = 'Compare these two garden plans';
      await tick();
      final sent = controller.snapshotDraft();
      await binding.bind(context('birch'), preserveInput: true);
      expect(controller.text, 'Compare these two garden plans');
      await binding.markSent(origin, sent);
      controller.clear();
      await tick();
      await binding.bind(origin);
      expect(controller.text, isEmpty);
      expect(store.values[''], '');
    },
  );

  test(
    'commit cleanup preserves an input edited after the send began',
    () async {
      final origin = context('birch');
      await binding.bind(origin);
      controller.text = 'Sent text';
      await tick();
      final sent = controller.snapshotDraft();
      controller.text = 'A newer input';
      await binding.markSent(origin, sent);
      expect(store.values['birch'], snapshot('A newer input'));
      expect(controller.text, 'A newer input');
    },
  );
  test('typing during committed cleanup survives rebinding', () async {
    final origin = context('birch');
    await binding.bind(origin);
    controller.text = 'Sent text';
    await tick();
    final sent = controller.snapshotDraft();
    final delayed = Completer<void>();
    store.pendingClear = delayed;
    final cleanup = binding.markSent(origin, sent);
    await tick();
    controller.text = 'Fold another blue panel';
    await tick();
    delayed.complete();
    await cleanup;
    await binding.bind(context('cedar'));
    await binding.bind(origin);
    expect(controller.text, 'Fold another blue panel');
    expect(store.values['birch'], snapshot('Fold another blue panel'));
  });

  test(
    'an exact native session remap carries the input to its new identity',
    () async {
      final original = context('runtime');
      final next = context('session');
      await binding.bind(original);
      controller.text = 'Keep this unsent input';
      await tick();
      await binding.bind(next, remapped: true);
      expect(controller.text, 'Keep this unsent input');
      expect(store.values['runtime'], isNull);
      expect(store.values['session'], snapshot('Keep this unsent input'));
      await binding.bind(context('other'));
      await binding.bind(next);
      expect(controller.text, 'Keep this unsent input');
    },
  );
  test('a remap flag cannot transfer input into a different account', () async {
    await binding.bind(context('runtime'));
    controller.text = 'Input for the first account';
    await tick();
    final other = _Store(database);
    await binding.bind(
      context('session', account: 'other', storage: other),
      remapped: true,
    );
    expect(controller.text, isEmpty);
    expect(other.values, isEmpty);
    expect(store.values['runtime'], snapshot('Input for the first account'));
  });
  test(
    'signing in again after local data is cleared cannot revive a memory draft',
    () async {
      await binding.bind(context('birch', session: Object()));
      controller.text = 'Input before sign-out';
      await tick();
      final clearedAccount = _Store(database);
      await binding.bind(
        context('birch', session: Object(), storage: clearedAccount),
      );
      expect(controller.text, isEmpty);
      expect(clearedAccount.values, isEmpty);
    },
  );
}
