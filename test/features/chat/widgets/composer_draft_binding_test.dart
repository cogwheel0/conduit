import 'dart:async';
import 'dart:convert';

import 'package:conduit/features/chat/controllers/composer_draft_binding.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/chat/widgets/mention_text_controller.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show MessageBoxes;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/fake_time.dart';

class _Store extends ComposerDraftStore {
  _Store(super.database);

  final values = <String, String>{};
  final aliases = <String, String>{};
  Completer<String?>? pendingRead;

  /// Completed as a read begins, for a test that waits for the bind to
  /// reach it.
  Completer<void>? readStarted;
  Completer<void>? pendingClear;
  bool failRead = false;
  bool failWrite = false;

  /// When set, each save waits on a gate of its own, added here in order.
  List<Completer<void>>? heldSaves;

  @override
  Future<String> resolveChatId(String scope, String chatId) async =>
      aliases[chatId] ?? chatId;

  @override
  Future<String?> read(String scope, String chatId) async {
    if (readStarted?.isCompleted == false) readStarted!.complete();
    if (failRead) throw StateError('Synthetic disk failure');
    return pendingRead?.future ?? values[chatId];
  }

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) => save(scope, chatId, content(values[chatId] ?? ''));

  @override
  Future<void> save(String scope, String chatId, String content) async {
    if (failWrite) throw StateError('Synthetic disk failure');
    final held = heldSaves;
    if (held != null) {
      final gate = Completer<void>();
      held.add(gate);
      await gate.future;
    }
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
    final (:shown, :covered) = uncoverDraft(values[chatId] ?? '');
    if (shown == content) values[chatId] = covered?.draft ?? '';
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

/// The text a row shows, whatever it lies over.
String? shownIn(String? row) => row == null ? null : uncoverDraft(row).shown;

Future<void> tick() => Future<void>.delayed(Duration.zero);

void main() {
  late AppDatabase database;
  late _Store store;
  late MentionTextEditingController controller;
  late ComposerDraftBinding binding;
  late List<({bool loading, void Function() retry})> failures;
  late List<String> bound;
  late int over;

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

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    store = _Store(database);
    controller = MentionTextEditingController();
    failures = [];
    bound = [];
    over = 0;
    binding = ComposerDraftBinding(
      controller,
      onFailure: (loading, retry) {
        failures.add((loading: loading, retry: retry));
      },
      onBound: () => bound.add(binding.context!.chatId),
      onFailureOver: () => over++,
    );
  });

  tearDown(() async {
    await binding.dispose();
    controller.dispose();
    await database.close();
  });

  for (final (what, row, covered) in [
    ('over what a text put in covers', 'cover', 'Underneath'),
    ('over plain words', 'plain', null),
  ]) {
    test('words that come back once their box is gone are $what', () async {
      await binding.bind(context('a'));
      controller.text = 'Which shelf?';
      final sent = controller.snapshotDraft();
      binding.emptyFor(1);
      await binding.dispose();
      store.values['a'] = row == 'plain'
          ? 'Newer'
          : coverDraft(snapshot('Newer'), (
              draft: snapshot('Underneath'),
              since: DateTime.utc(2026),
            ));

      await binding.giveBack(context('a'), sent);

      final stored = uncoverDraft(store.values['a']!);
      expect((jsonDecode(stored.shown) as Map)['text'], 'Which shelf?\n\nNewer');
      expect(
        stored.covered?.draft == null
            ? null
            : (jsonDecode(stored.covered!.draft!) as Map)['text'],
        covered,
      );
    });
  }

  test('words that come back reach the box that shows their draft now, and its '
      'next letter keeps them', () async {
    final boxes = MessageBoxes();
    ComposerDraftBinding box(MentionTextEditingController controller) =>
        ComposerDraftBinding(controller, boxes: boxes, onFailure: (_, _) {});
    final first = box(controller);
    await first.bind(context('a'));
    controller.text = 'Which shelf?';
    final sent = controller.snapshotDraft();
    first.emptyFor(1);
    await first.dispose();
    final later = MentionTextEditingController();
    addTearDown(later.dispose);
    final second = box(later);
    await second.bind(context('a'));

    await first.giveBack(context('a'), sent);
    expect(later.text, 'Which shelf?');
    later.text = '${later.text} And';
    await second.flush();
    expect(shownIn(store.values['a']), contains('Which shelf? And'));
    await second.dispose();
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

  for (final left in [false, true]) {
    test('a text that goes along into the chat its send makes is gone there '
        'once it is sent${left ? ', though the box is left at once' : ''}',
        () async {
      final origin = (
        owner: context('a').owner,
        scope: 'new:',
        chatId: '',
        store: store as ComposerDraftStore?,
        temporary: false,
      );
      await binding.bind(origin);
      controller.text = 'Fold a paper lantern.';
      await tick();
      final sent = controller.snapshotDraft();
      await binding.bind(context('local'), preserveInput: true);
      // The server has made the chat: its row moves, then the box is told.
      await binding.flush();
      await store.remap('chat', 'local', 'made');
      await binding.bind(context('made'), preserveInput: true);
      await tick();
      expect(controller.text, 'Fold a paper lantern.');

      final marked = binding.markSent(origin, sent);
      if (left) {
        await binding.dispose();
        await marked;
      } else {
        await marked;
        controller.clear();
        await tick();
        expect(controller.text, isEmpty);
      }
      expect(store.values[''], '');
      expect(store.values['made'] ?? '', isEmpty);
    });
  }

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

  test('each bind that lands says so, the same empty text included, and a '
      'bind overtaken by another does not', () async {
    // The native chat page learns which chat the composer holds from this:
    // two empty drafts change no text.
    await binding.bind(context('reef'));
    // Loaded once the chat's saved draft has been read, not before.
    store.values['lagoon'] = snapshot('Saved notes');
    store.pendingRead = Completer<String?>();
    store.readStarted = Completer<void>();
    final lagoon = binding.bind(context('lagoon'));
    await store.readStarted!.future;
    expect(binding.context?.chatId, 'lagoon');
    expect(binding.settled, isFalse);
    expect(binding.isLoading, isTrue);
    expect(bound, ['reef']);
    store.pendingRead!.complete(store.values['lagoon']);
    store.pendingRead = null;
    await lagoon;
    expect(binding.settled, isTrue);
    expect(binding.readFailed, isFalse);
    expect(controller.text, 'Saved notes');
    expect(bound, ['reef', 'lagoon']);
    // A read that fails still settles: the input is the composer's own
    // then, as Flutter's field goes on after a failed read.
    store.failRead = true;
    await binding.bind(context('atoll'));
    expect(binding.settled, isTrue);
    expect(binding.readFailed, isTrue, reason: 'its saved draft is unknown');
    expect(bound, ['reef', 'lagoon', 'atoll']);
    store.failRead = false;
    await Future.wait([
      binding.bind(context('shoal')),
      binding.bind(context('cove')),
    ]);
    expect(bound, ['reef', 'lagoon', 'atoll', 'cove']);
    // A new chat is no different: until its saved draft is read the binding
    // is not settled and says nothing, so the native page's message box
    // (which takes typing only on that report) stays closed meanwhile.
    final newChat = (
      owner: context('reef').owner,
      scope: 'new:',
      chatId: '',
      store: store as ComposerDraftStore?,
      temporary: false,
    );
    store.values[''] = snapshot('Unsent first words');
    store.pendingRead = Completer<String?>();
    store.readStarted = Completer<void>();
    final opened = binding.bind(newChat);
    await store.readStarted!.future;
    expect(binding.context?.chatId, '');
    expect(binding.settled, isFalse);
    expect(binding.isLoading, isTrue);
    expect(bound, ['reef', 'lagoon', 'atoll', 'cove']);
    store.pendingRead!.complete(store.values['']);
    store.pendingRead = null;
    await opened;
    expect(binding.settled, isTrue);
    expect(binding.readFailed, isFalse);
    expect(controller.text, 'Unsent first words');
    expect(bound, ['reef', 'lagoon', 'atoll', 'cove', '']);
  });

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

  test('words dictated into a chat left before the database was open are saved '
      'once it is, though nobody comes back', () async {
    _Store? opened;
    final early = ComposerDraftBinding(
      controller,
      onFailure: (_, _) => fail('nothing here fails'),
      storeOf: (_) => opened,
    );
    addTearDown(early.dispose);
    final origin = context('', available: false);
    await early.bind(origin);
    controller.text = 'Pack';
    await tick();
    final expected = controller.snapshotDraft();
    await early.bind(context('b', available: false));
    expect(
      await early.applyDictation(
        origin,
        expected,
        snapshot('Pack the paper lantern'),
      ),
      isTrue,
    );
    expect(store.values, isEmpty);

    opened = store;
    await early.bind(context('b'));
    await tick();

    // The app is gone; the next one reads what is there.
    expect(store.values[''], snapshot('Pack the paper lantern'));
    expect(controller.text, isEmpty);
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
      expect(controller.text, 'An earlier draft');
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
      controller.clear();
      await tick();
      expect(controller.text, 'Previously saved');
      expect(store.values['birch'], snapshot('Previously saved'));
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

  fakeTimeTest('a save that still fails is said again once its notice is long '
      'gone, not on every edit', () async {
    await binding.bind(context('birch'));
    store.failWrite = true;
    for (var second = 0; second < 20; second++) {
      controller.text = 'Edit $second';
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    expect(failures, hasLength(1));

    await Future<void>.delayed(const Duration(seconds: 15));
    controller.text = 'A later edit';
    await tick();
    expect(failures, hasLength(2));
    store.failWrite = false;
    failures.last.retry();
    await tick();
    expect(store.values['birch'], snapshot('A later edit'));
  });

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

  test('a failure is over once the draft is saved, or the input moves '
      'on', () async {
    await binding.bind(context('birch'));
    store.failWrite = true;
    controller.text = 'Fold a paper lantern.';
    await binding.flush();
    expect(failures, hasLength(1));
    expect(over, 0);
    store.failWrite = false;
    controller.text = 'Fold two paper lanterns.';
    await binding.flush();
    expect(over, 1);
    controller.text = 'Fold three.';
    await binding.flush();
    expect(over, 1);

    store.failWrite = true;
    controller.text = 'Fold four.';
    await binding.flush();
    expect(failures, hasLength(2));
    await binding.bind(context('cedar'));
    expect(over, 2);
  });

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

  for (final left in [false, true]) {
    test('words dictated during committed cleanup are kept'
        '${left ? ', also with another chat open' : ''}', () async {
      final origin = context('birch');
      await binding.bind(origin);
      controller.text = 'Sent text';
      await tick();
      final sent = controller.snapshotDraft();
      final delayed = Completer<void>();
      store.pendingClear = delayed;
      final cleanup = binding.markSent(origin, sent);
      await tick();
      if (left) await binding.bind(context('cedar'));
      final spoken = snapshot('Fold another blue panel');
      expect(await binding.applyDictation(origin, sent, spoken), isTrue);
      delayed.complete();
      await cleanup;
      expect(store.values['birch'], spoken);
      await binding.bind(context('willow'));
      await binding.bind(origin);
      expect(controller.text, 'Fold another blue panel');
    });
  }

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

      await binding.bind(source);
      expect(controller.text, 'Existing source draft');
      await binding.bind(newChat);
      expect(controller.text, 'Handoff prompt');
      controller.clear();
      await tick();
      expect(controller.text, 'Older unsent new-chat draft');
    },
  );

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
      expect(shownIn(store.values['created-chat']), snapshot('Ask intent prompt'));
    },
  );

  test('a text the app puts in is posted alone from an open chat, whose draft '
      'is back in the box, mentions too', () async {
    final chat = context('birch');
    await binding.bind(chat);
    controller.text = 'Ask @Oak';
    controller.addMention(4, 8, id: 'oak', label: 'Oak');
    await tick();
    await binding.applyPrefill(chat, 'Shared');
    final sent = controller.snapshotDraft();
    expect(sent, snapshot('Shared'));
    await binding.markSent(chat, sent);
    controller.clear();
    await tick();
    expect(controller.toWireFormat(), 'Ask <@M:oak|Oak>');
    await binding.flush();
    expect(store.values['birch'], controller.snapshotDraft());
  });

  test('words that join a text the app put in go below it as it is by then, '
      'and alone over a draft of the user\'s own', () async {
    final chat = context('birch');
    await binding.bind(chat);
    controller.text = 'My own';
    await tick();
    await binding.applyPrefill(chat, 'Tides', below: true);
    expect(controller.text, 'Tides');
    await binding.applyPrefill(chat, 'Tides', below: true);
    expect(controller.text, 'Tides');
    await binding.applyPrefill(chat, 'Lamps', below: true);
    expect(controller.text, 'Tides\n\nLamps');
    // The last one again is there once; one further up can be meant.
    await binding.applyPrefill(chat, 'Lamps', below: true);
    expect(controller.text, 'Tides\n\nLamps');
    await binding.applyPrefill(chat, 'Tides', below: true);
    expect(controller.text, 'Tides\n\nLamps\n\nTides');

    controller.text = 'Tides, changed';
    await tick();
    await binding.applyPrefill(chat, 'Nets', below: true);
    expect(controller.text, 'Tides, changed\n\nNets');
    await binding.applyPrefill(chat, 'Nets', below: true);
    expect(controller.text, 'Tides, changed\n\nNets');

    // Emptied: the user's draft is back, and stays under what comes.
    controller.clear();
    await tick();
    expect(controller.text, 'My own');
    await binding.applyPrefill(chat, 'Sails', below: true);
    expect(controller.text, 'Sails');
    controller.clear();
    await tick();
    expect(controller.text, 'My own');
  });

  group('a prefill when one new chat replaces another', () {
    late _Store hermesStore;

    ComposerDraftContext newChat(
      String backend,
      String scope,
      _Store? storage,
    ) => (
      owner: (
        backend: backend,
        account: 'example',
        principal: 'reader',
        session: null,
      ),
      scope: scope,
      chatId: '',
      store: storage,
      temporary: false,
    );

    bool anyNewChat(ComposerDraftContext current) => current.chatId.isEmpty;

    setUp(() => hermesStore = _Store(database));

    test('moves an untouched prefill and empties the old draft', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      store.values[''] = snapshot('Older unsent new-chat draft');
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );

      await binding.bind(accountNew);
      await tick();

      expect(controller.text, 'Shared prompt');
      expect(hermesStore.values[''], '');

      controller.text = 'Shared prompt, then edited';
      await binding.bind(hermesNew);
      expect(controller.text, '');
      await binding.bind(accountNew);
      expect(controller.text, 'Shared prompt, then edited');
      controller.clear();
      await tick();
      expect(controller.text, 'Older unsent new-chat draft');
    });

    test('keeps the old draft when the new one fails to save', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      store.failWrite = true;

      await binding.bind(accountNew);
      await tick();

      expect(controller.text, 'Shared prompt');
      expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));
      expect(failures, hasLength(1));

      store.failWrite = false;
      failures.single.retry();
      await tick();

      expect(shownIn(store.values['']), snapshot('Shared prompt'));
      expect(hermesStore.values[''], '');
    });

    test('keeps the old draft when only another chat saves', () async {
      final otherStore = _Store(database);
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      store.failWrite = true;
      await binding.bind(accountNew);

      await binding.bind(context('chat-2', storage: otherStore));
      controller.text = 'Chat two words';
      await tick();

      expect(otherStore.values['chat-2'], snapshot('Chat two words'));
      expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));
    });

    test('keeps the old draft when only an earlier save lands', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      final saves = store.heldSaves = <Completer<void>>[];
      await binding.bind(accountNew);
      controller.text = 'Earlier words';
      await tick();
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );

      final moving = binding.bind(accountNew);
      await tick();
      expect(saves, hasLength(2));
      saves[0].complete();
      await tick();
      saves[1].completeError(StateError('Synthetic disk failure'));
      store.heldSaves = null;
      await moving;
      await tick();

      expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));
    });

    test('clears the old draft when the move saves after closing', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      final saves = store.heldSaves = <Completer<void>>[];

      final moving = binding.bind(accountNew);
      await tick();
      final closing = binding.dispose();
      store.heldSaves = null;
      saves.single.complete();
      await moving;
      await closing;
      await tick();

      expect(shownIn(store.values['']), snapshot('Shared prompt'));
      expect(hermesStore.values[''], '');
    });

    test('keeps the old draft until a storeless new chat saves', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );

      await binding.bind(newChat('account', 'new:', null));
      await tick();
      expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));

      await binding.bind(newChat('account', 'new:', store));
      await tick();
      expect(shownIn(store.values['']), snapshot('Shared prompt'));
      expect(hermesStore.values[''], '');
    });

    test('clears the first draft once a later move saves', () async {
      final otherStore = _Store(database);
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      final otherNew = newChat('other', 'new:other:', otherStore);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      store.failWrite = true;
      await binding.bind(accountNew);

      await binding.bind(otherNew);
      await tick();

      expect(controller.text, 'Shared prompt');
      expect(shownIn(otherStore.values['']), snapshot('Shared prompt'));
      expect(hermesStore.values[''], '');
    });

    for (final (how, end) in [
      ('sent', (ComposerDraftContext chat) async {
        await binding.markSent(chat, controller.snapshotDraft());
        controller.clear();
      }),
      ('sent from a box emptied for it', (_) async {
        binding.emptyFor(1);
        await tick();
        expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));
        binding.sendTaken(1);
      }),
      ('removed', (_) async => controller.clear()),
    ]) {
      test('keeps the old draft when the new chat turns temporary before it '
          'has a store, until the text is $how', () async {
        final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
        hermesStore.values[''] = snapshot('My draft');
        await binding.bind(hermesNew);
        await binding.applyPrefill(
          hermesNew,
          'Shared prompt',
          follows: anyNewChat,
        );
        final storeless = newChat('account', 'new:', null);
        await binding.bind(storeless);
        final temporary = (
          owner: storeless.owner,
          scope: storeless.scope,
          chatId: '',
          store: null,
          temporary: true,
        );
        await binding.bind(temporary);
        await tick();
        expect(controller.text, 'Shared prompt');
        expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));

        await end(temporary);
        await tick();
        expect(hermesStore.values[''], snapshot('My draft'));
      });
    }

    test('empties the old draft when the new one showed the same text already',
        () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      await binding.bind(accountNew);
      await binding.applyPrefill(accountNew, 'Shared prompt');
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      await binding.bind(accountNew);
      await tick();
      expect(shownIn(store.values['']), snapshot('Shared prompt'));
      expect(hermesStore.values[''], '');
    });

    test('keeps what was dictated into the old draft before the new one is '
        'saved', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      final saves = store.heldSaves = <Completer<void>>[];
      final moving = binding.bind(accountNew);
      await tick();

      final said = snapshot('Shared prompt, and said');
      expect(
        await binding.applyDictation(
          hermesNew,
          snapshot('Shared prompt'),
          said,
        ),
        isTrue,
      );
      store.heldSaves = null;
      saves.single.complete();
      await moving;
      await tick();

      expect(shownIn(store.values['']), snapshot('Shared prompt'));
      expect(shownIn(hermesStore.values['']), said);
    });

    test('leaves an edited prefill where it was edited', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      final accountNew = newChat('account', 'new:', store);
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: anyNewChat,
      );
      controller.text = 'Shared prompt, edited';
      await binding.flush();

      await binding.bind(accountNew);

      expect(controller.text, '');
      expect(shownIn(hermesStore.values['']), snapshot('Shared prompt, edited'));
    });

    test('never moves it into an existing chat', () async {
      final hermesNew = newChat('hermes', 'new:hermes:agent:', hermesStore);
      store.values['chat-2'] = snapshot('Chat two draft');
      await binding.bind(hermesNew);
      await binding.applyPrefill(
        hermesNew,
        'Shared prompt',
        follows: (_) => true,
      );

      await binding.bind(context('chat-2'));

      expect(controller.text, 'Chat two draft');
      expect(shownIn(hermesStore.values['']), snapshot('Shared prompt'));
    });
  });

  group('a draft typed in a chat that changes its store', () {
    late _Store later;
    late ComposerDraftContext before;
    late ComposerDraftContext after;

    setUp(() async {
      later = _Store(database);
      before = context('birch');
      after = context('birch', storage: later);
      await binding.bind(before);
      controller.text = 'Fold a paper lantern.';
      await tick();
    });

    test('stays in the old one until the new one has it', () async {
      final saves = later.heldSaves = <Completer<void>>[];
      final moving = binding.bind(after);
      await tick();
      expect(store.values['birch'], snapshot('Fold a paper lantern.'));

      later.heldSaves = null;
      saves.single.complete();
      await moving;
      await tick();
      expect(later.values['birch'], snapshot('Fold a paper lantern.'));
      expect(store.values['birch'], '');
    });

    test('stays in the old one while the new one fails, and is there once '
        'when the chat goes back', () async {
      later.failWrite = true;
      await binding.bind(after);
      await tick();
      expect(controller.text, 'Fold a paper lantern.');
      expect(store.values['birch'], snapshot('Fold a paper lantern.'));

      await binding.bind(before);
      await tick();
      expect(controller.text, 'Fold a paper lantern.');
      expect(store.values['birch'], snapshot('Fold a paper lantern.'));
      controller.clear();
      await tick();
      expect(controller.text, isEmpty);
    });

    test('is saved at the next try, and only then leaves the old one',
        () async {
      later.failWrite = true;
      await binding.bind(after);
      await tick();
      later.failWrite = false;
      failures.single.retry();
      await tick();
      expect(later.values['birch'], snapshot('Fold a paper lantern.'));
      expect(store.values['birch'], '');
    });

    test('leaves the old row alone when that holds other words by then',
        () async {
      final saves = later.heldSaves = <Completer<void>>[];
      final moving = binding.bind(after);
      await tick();
      store.values['birch'] = snapshot('Said into another box.');
      later.heldSaves = null;
      saves.single.complete();
      await moving;
      await tick();
      expect(later.values['birch'], snapshot('Fold a paper lantern.'));
      expect(store.values['birch'], snapshot('Said into another box.'));
    });
  });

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
