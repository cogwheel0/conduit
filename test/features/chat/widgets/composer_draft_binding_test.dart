import 'dart:async';

import 'package:conduit/features/chat/controllers/composer_draft_binding.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/chat/widgets/mention_text_controller.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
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
  Future<String?> read(String scope, String chatId) async {
    if (failRead) throw StateError('Synthetic disk failure');
    return pendingRead?.future ?? values[chatId];
  }

  @override
  Future<void> save(String scope, String chatId, String content) async {
    if (failWrite) throw StateError('Synthetic disk failure');
    values[chatId] = content;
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
    String scope = 'chat',
  }) => (
    owner: (
      backend: 'account',
      account: account,
      principal: 'reader',
      session: session,
    ),
    scope: scope,
    chatId: id,
    store: available && !temporary ? storage ?? store : null,
    temporary: temporary,
  );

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

  test(
    'prefill during a pending chat switch keeps the source draft and fills the destination',
    () async {
      final source = context('chat-1');
      final newChat = (
        owner: source.owner,
        scope: 'new:',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      store.values[''] = snapshot('Older unsent new-chat draft');
      await binding.bind(source);
      controller.text = 'Existing source draft';
      await binding.flush();

      final switching = binding.bind(newChat);
      final prefilling = binding.applyPrefill(newChat, 'Handoff prompt');
      await Future.wait([switching, prefilling]);

      expect(await prefilling, isTrue);
      expect(controller.text, 'Handoff prompt');
      expect(
        controller.selection,
        const TextSelection.collapsed(offset: 'Handoff prompt'.length),
      );
      expect(store.values['chat-1'], snapshot('Existing source draft'));
      expect(store.values[''], snapshot('Handoff prompt'));

      await binding.bind(source);
      expect(controller.text, 'Existing source draft');
      await binding.bind(newChat);
      expect(controller.text, 'Handoff prompt');
    },
  );

  test(
    'an unedited prefill moves with the composer to the next new chat',
    () async {
      final hermes = (
        owner: (backend: 'hermes', account: 'one', principal: 'r', session: null),
        scope: 'new:hermes:one:',
        chatId: '',
        store: null,
        temporary: false,
      );
      final account = (
        owner: (
          backend: 'account',
          account: 'example',
          principal: 'reader',
          session: null,
        ),
        scope: 'new:',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      await binding.bind(hermes);
      expect(await binding.applyPrefill(hermes, 'Handoff prompt'), isTrue);

      await binding.bind(account, preservePrefill: true);

      expect(controller.text, 'Handoff prompt');
      expect(store.values[''], snapshot('Handoff prompt'));
    },
  );

  test('an edited prefill stays with the new chat it was started in', () async {
    final first = _Store(database);
    final second = _Store(database);
    final origin = context('', scope: 'new:', storage: first);
    final next = context('', scope: 'new:other', storage: second);
    await binding.bind(origin);
    expect(await binding.applyPrefill(origin, 'Handoff prompt'), isTrue);
    controller.text = 'Handoff prompt, edited';
    await tick();

    await binding.bind(next, preservePrefill: true);

    expect(controller.text, isEmpty);
    expect(first.values[''], snapshot('Handoff prompt, edited'));
    expect(second.values, isEmpty);
  });

  test('a prefill does not follow a plain chat switch', () async {
    final first = _Store(database);
    final second = _Store(database);
    final origin = context('', scope: 'new:', storage: first);
    await binding.bind(origin);
    expect(await binding.applyPrefill(origin, 'Handoff prompt'), isTrue);

    await binding.bind(context('', scope: 'new:other', storage: second));

    expect(controller.text, isEmpty);
    expect(first.values[''], snapshot('Handoff prompt'));
    expect(second.values, isEmpty);
  });

  test('a prefill does not follow the composer into another account', () {
    final hermes = (
      owner: (backend: 'hermes', account: 'one', principal: 'r', session: null),
      scope: 'new:hermes:one:',
      chatId: '',
      store: null,
      temporary: false,
    );
    final account = (
      owner: (
        backend: 'account',
        account: 'example',
        principal: 'reader',
        session: null,
      ),
      scope: 'new:',
      chatId: '',
      store: store as ComposerDraftStore?,
      temporary: false,
    );
    final otherAccount = (
      owner: (
        backend: 'account',
        account: 'example',
        principal: 'someone else',
        session: null,
      ),
      scope: 'new:',
      chatId: '',
      store: store as ComposerDraftStore?,
      temporary: false,
    );

    bool settles(ComposerDraftContext from, ComposerDraftContext to) =>
        isNewChatSettlement(previous: from, next: to, pendingFolderId: null);

    expect(settles(hermes, account), isTrue);
    expect(settles(account, hermes), isTrue);
    expect(settles(account, otherAccount), isFalse);
    expect(settles(hermes, otherAccount), isTrue);
  });

  test('a prefill does not outlive the account it was applied under', () {
    ({String? serverId, String? userId}) account(String? server, String? user) =>
        (serverId: server, userId: user);

    bool same(({String? serverId, String? userId}) applied, ({
      String? serverId,
      String? userId,
    }) now) => samePrefillAccount(applied: applied, now: now);

    expect(same(account('s', 'u'), account('s', 'u')), isTrue);
    // Unknown when the prefill arrived, known now: the same account, settling.
    expect(same(account(null, null), account('s', 'u')), isTrue);
    expect(same(account('s', null), account('s', 'u')), isTrue);
    // Known then unknown: an account boundary cleared the user; hold it back.
    expect(same(account('s', 'u'), account('s', null)), isFalse);
    expect(same(account('s', 'u'), account(null, 'u')), isFalse);
    // Another known server or user is another account.
    expect(same(account('s', 'u'), account('t', 'u')), isFalse);
    expect(same(account('s', 'u'), account('s', 'v')), isFalse);
  });

  test('a temporary-mode rebind keeps the prefill it carried', () async {
    final first = _Store(database);
    final second = _Store(database);
    final origin = context('', scope: 'new:origin', storage: first);
    final switched = context('', scope: 'new:switched', storage: second);
    await binding.bind(origin);
    expect(await binding.applyPrefill(origin, 'Handoff prompt'), isTrue);

    // Temporary mode keeps the same draft key and the same input.
    await binding.bind(
      context('', scope: 'new:origin', temporary: true, storage: first),
    );
    expect(controller.text, 'Handoff prompt');

    await binding.bind(switched, preservePrefill: true);

    expect(controller.text, 'Handoff prompt');
    expect(second.values[''], snapshot('Handoff prompt'));
  });

  test('a draft that only matches a prefill does not follow the composer', () async {
    final first = _Store(database);
    final second = _Store(database);
    final third = _Store(database);
    second.values[''] = snapshot('Handoff prompt');
    final origin = context('', scope: 'new:first', storage: first);
    final same = context('', scope: 'new:same', storage: second);
    final next = context('', scope: 'new:next', storage: third);
    await binding.bind(origin);
    expect(await binding.applyPrefill(origin, 'Handoff prompt'), isTrue);

    // Another chat already holding the same text is not the prefill.
    await binding.bind(same);
    expect(controller.text, 'Handoff prompt');
    await binding.bind(next, preservePrefill: true);

    expect(controller.text, isEmpty);
    expect(third.values, isEmpty);
  });

  test(
    'prefill after a first send keeps the input bound to the created chat',
    () async {
      final newChat = (
        owner: context('a').owner,
        scope: 'new:',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      final created = context('created-chat');
      await binding.bind(newChat);
      await binding.bind(created, preserveInput: true);

      expect(await binding.applyPrefill(created, 'Ask intent prompt'), isTrue);
      expect(controller.text, 'Ask intent prompt');
      expect(store.values['created-chat'], snapshot('Ask intent prompt'));
    },
  );

  test(
    'prefill is dropped if the composer switches away before it applies',
    () async {
      final source = context('chat-1');
      final other = context('chat-2');
      final newChat = (
        owner: source.owner,
        scope: 'new:',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      store.values['chat-2'] = snapshot('Other chat draft');
      await binding.bind(source);
      controller.text = 'Existing source draft';
      await binding.flush();

      final switchingToNew = binding.bind(newChat);
      final prefilling = binding.applyPrefill(newChat, 'Stale handoff prompt');
      final switchingToOther = binding.bind(other);
      await Future.wait([switchingToNew, prefilling, switchingToOther]);

      expect(await prefilling, isFalse);
      expect(controller.text, 'Other chat draft');
      expect(store.values['chat-1'], snapshot('Existing source draft'));
      expect(store.values['chat-2'], snapshot('Other chat draft'));
      expect(store.values[''], isNull);

      expect(
        await binding.applyPrefill(newChat, 'Late handoff prompt'),
        isFalse,
      );
      expect(controller.text, 'Other chat draft');
    },
  );
}
