import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesOpeningSessionIdProvider;
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _heron = Model(id: 'heron', name: 'Heron');
const _finch = Model(id: 'finch', name: 'Finch');

class _Active extends ActiveConversationNotifier {
  _Active(this.chat);
  final Conversation? chat;
  @override
  Conversation? build() => chat;
  @override
  void set(Conversation? conversation) => state = conversation;
}

class _Selected extends SelectedModel {
  _Selected(this.model);
  final Model? model;
  @override
  Model? build() => model;
  @override
  void set(Model? model, {bool allowHidden = false}) => state = model;
}

class _Models extends Models {
  _Models(this.models, this.gate);
  final List<Model> models;
  final Future<void>? gate;
  @override
  Future<List<Model>> build() async {
    await gate;
    return models;
  }
}

class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

class _Account extends Notifier<String> {
  _Account(this.first);
  final String first;
  @override
  String build() => first;
  void use(String id) => state = id;
}

class _Temporary extends TemporaryChatEnabled {
  _Temporary(this.on);
  final bool on;
  @override
  bool build() => on;
}

final _account = NotifierProvider<_Account, String>(() => _Account('red'));

final _selection =
    NotifierProvider<
      ConversationSelectionController,
      ConversationSelectionState
    >(ConversationSelectionController.new);

/// The recovery, made at launch as the app makes it.
final _back = Provider<PhotoPickReturn?>((ref) {
  final pick = PendingPhotoPick.take();
  return pick == null ? null : PhotoPickReturn(ref, pick);
});

Conversation _chat(
  String id, [
  ChatStorageKind storage = ChatStorageKind.openWebUi,
]) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Example',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  storage,
);

/// The photo picker's message box, remembered over a restart.
void main() {
  late AppDatabase database;

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await database.close();
  });

  /// One run of the app. [chatLoad] and [modelLoad] hold a load open.
  ProviderContainer run({
    String account = 'red',
    String user = 'wren',
    bool ready = true,
    Conversation? active,
    Model selected = _heron,
    List<Model> models = const [_heron, _finch],
    bool temporary = false,
    bool temporaryByDefault = false,
    Future<Conversation>? chatLoad,
    Future<void>? modelLoad,
  }) {
    final container = ProviderContainer(
      overrides: [
        _account.overrideWith(() => _Account(account)),
        chatEntryReadyProvider.overrideWithValue(ready),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appSettingsProvider.overrideWithValue(
          AppSettings(temporaryChatByDefault: temporaryByDefault),
        ),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('synthetic'),
        activeServerProvider.overrideWith((ref) async {
          final id = ref.watch(_account);
          return ServerConfig(id: id, name: id, url: 'https://$id.example.com');
        }),
        currentUserProvider2.overrideWithValue(
          User(
            id: user,
            username: user,
            email: '$user@example.com',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        appDatabaseProvider.overrideWithValue(database),
        directLocalDatabaseProvider.overrideWithValue(database),
        apiServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(() => _Active(active)),
        selectedModelProvider.overrideWith(() => _Selected(selected)),
        modelsProvider.overrideWith(() => _Models(models, modelLoad)),
        if (temporary)
          temporaryChatEnabledProvider.overrideWith(() => _Temporary(true)),
        for (final id in ['harbour', 'pier'])
          for (final storage in ChatStorageKind.values)
            loadConversationProvider(conversationScopedId(_chat(id, storage)))
                .overrideWith(
                  (ref) => id == 'harbour' && chatLoad != null
                      ? chatLoad
                      : Future.value(_chat(id, storage)),
                ),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(account);
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    return container;
  }

  /// Opens a picker in [before] and has the app close behind it.
  Future<void> closedBehindPicker(ProviderContainer before) async {
    await before.read(activeServerProvider.future);
    await PendingPhotoPick.capture(before.read)?.remember();
    before.dispose();
  }

  /// The recovery in [after], opening chats as the app does.
  Future<bool> comeBack(ProviderContainer after) async {
    final back = after.read(_back)!;
    await after.read(activeServerProvider.future);
    return back.show(
      timeout: Duration.zero,
      openChat: (chat, stillWanted) async {
        final result = await after
            .read(_selection.notifier)
            .selectWhile(chat, stillWanted);
        return result.disposition == ConversationSelectionDisposition.committed;
      },
    );
  }

  String? shownChat(ProviderContainer container) =>
      container.read(activeConversationProvider)?.id;

  test('a saved chat is opened again, with the model it had', () async {
    await closedBehindPicker(run(active: _chat('harbour'), selected: _finch));
    final after = run();

    expect(await comeBack(after), isTrue);
    expect(shownChat(after), 'harbour');
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  test('a new chat comes back without opening one', () async {
    await closedBehindPicker(run(selected: _finch));
    final after = run();

    expect(await comeBack(after), isTrue);
    expect(shownChat(after), isNull);
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  test('a saved chat comes back where new chats start temporary', () async {
    await closedBehindPicker(run(active: _chat('harbour')));

    expect(await comeBack(run(temporaryByDefault: true)), isTrue);
  });

  for (final (name, launch) in <(String, ProviderContainer Function())>[
    ('another account is in use', () => run(account: 'blue')),
    ('another user signed in on the server', () => run(user: 'crane')),
    ('signed out', () => run(ready: false)),
    ('its model is no longer offered', () => run(models: [_finch])),
  ]) {
    test('nothing opens when $name', () async {
      await closedBehindPicker(run(active: _chat('harbour')));
      final after = launch();

      expect(await comeBack(after), isFalse);
      expect(shownChat(after), isNull);
    });
  }

  test('nothing comes back when the chat is gone', () async {
    await closedBehindPicker(run(active: _chat('harbour')));
    final load = Completer<Conversation>();
    final after = run(chatLoad: load.future, selected: _finch);
    final back = comeBack(after);
    await pumpEventQueue();
    load.completeError(StateError('gone'));

    expect(await back, isFalse);
    expect(shownChat(after), isNull);
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  /// What the person can do before the photo is back, and the chat that is
  /// then on screen.
  final actions =
      <String, (FutureOr<void> Function(ProviderContainer), String?)>{
        'starts a temporary chat': (
          (after) =>
              after.read(temporaryChatEnabledProvider.notifier).set(true),
          null,
        ),
        'starts a new chat in a folder': (
          (after) => after.read(pendingFolderIdProvider.notifier).set('boats'),
          null,
        ),
        'opens another chat': (
          (after) => after.read(_selection.notifier).select(_chat('pier')),
          'pier',
        ),
        'opens a chat of the same id from another store': (
          (after) => after
              .read(activeConversationProvider.notifier)
              .set(_chat('harbour', ChatStorageKind.directLocal)),
          'harbour',
        ),
        'opens another chat, then a new one': (
          (after) async {
            await after.read(_selection.notifier).select(_chat('pier'));
            after.read(activeConversationProvider.notifier).set(null);
          },
          null,
        ),
        'opens a Hermes session': (
          (after) => after
              .read(hermesOpeningSessionIdProvider.notifier)
              .set('session'),
          null,
        ),
        'picks a model': (
          (after) =>
              after.read(isManualModelSelectionProvider.notifier).set(true),
          null,
        ),
        'changes the account': (
          (after) async {
            after.read(_account.notifier).use('blue');
            await after.read(activeServerProvider.future);
            after
                .read(openWebUiCertifiedDatabaseServerProvider.notifier)
                .set('blue');
          },
          null,
        ),
      };
  for (final MapEntry(key: name, value: (act, chat)) in actions.entries) {
    test('recovery stops when the person $name while it waits', () async {
      // For the models of a new chat, for those of a saved one, and for the
      // saved chat itself.
      for (final (picked, waitsForChat) in [
        (null, false),
        (_chat('harbour'), false),
        (_chat('harbour'), true),
      ]) {
        await closedBehindPicker(run(active: picked));
        final load = Completer<Conversation>();
        final after = run(
          selected: _finch,
          chatLoad: waitsForChat ? load.future : null,
          modelLoad: waitsForChat ? null : load.future,
        );
        final back = comeBack(after);
        await pumpEventQueue();
        await act(after);
        load.complete(_chat('harbour'));

        expect(await back, isFalse);
        expect(shownChat(after), chat);
        expect(after.read(selectedModelProvider)?.id, 'finch');
      }
    });
  }

  test('recovery leaves a chat the person is still opening', () async {
    await closedBehindPicker(run(active: _chat('harbour')));
    final models = Completer<void>();
    final after = run(modelLoad: models.future);
    final back = comeBack(after);
    await pumpEventQueue();
    final opening = after.read(_selection.notifier).select(_chat('pier'));
    models.complete();

    expect(await back, isFalse);
    expect(
      (await opening).disposition,
      ConversationSelectionDisposition.committed,
    );
    expect(shownChat(after), 'pier');
  });

  test('an account still loading after the restart is waited for', () async {
    await closedBehindPicker(run());
    final after = run();
    final back = after.read(_back)!;

    // Its server is not read yet, so the account is not known at first.
    fakeAsync((async) {
      bool? shown;
      back.show(openChat: (_, _) async => false).then((value) => shown = value);
      async.elapse(const Duration(seconds: 1));
      expect(shown, isTrue);
    });
  });

  test('a chat of the same id from another store is not the pick\'s', () async {
    final container = run(active: _chat('harbour'));
    await container.read(activeServerProvider.future);
    final pick = PendingPhotoPick.capture(container.read)!;
    expect(pick.isShown(container.read), isTrue);

    container
        .read(activeConversationProvider.notifier)
        .set(_chat('harbour', ChatStorageKind.directLocal));

    expect(pick.isShown(container.read), isFalse);
  });

  test('a temporary chat remembers nothing', () async {
    await closedBehindPicker(run(temporary: true));

    expect(PendingPhotoPick.take(), isNull);
  });

  test('a picker that ends late leaves the next one\'s record', () async {
    final container = run(active: _chat('harbour'));
    await container.read(activeServerProvider.future);
    PendingPhotoPick capture(int second) => withClock(
      Clock.fixed(DateTime.utc(2026, 3, 4, 12, 0, second)),
      () => PendingPhotoPick.capture(container.read)!,
    );
    final first = capture(1);
    final second = capture(2);
    await first.remember();
    await second.remember();

    await first.forget();
    expect(
      PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick),
      isTrue,
    );
    await second.forget();
    expect(
      PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick),
      isFalse,
    );
  });

  test('what was remembered is read once, and not after a day', () async {
    final opened = DateTime.utc(2026, 3, 4, 12);
    PendingPhotoPick? taken(Duration later) =>
        withClock(Clock.fixed(opened.add(later)), PendingPhotoPick.take);
    Future<void> open() => withClock(
      Clock.fixed(opened),
      () => closedBehindPicker(run(active: _chat('harbour'))),
    );

    await open();
    expect(taken(const Duration(hours: 23))?.chatId, 'harbour');
    expect(taken(const Duration(hours: 23)), isNull);
    await open();
    expect(taken(const Duration(hours: 25)), isNull);
    expect(
      PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick),
      isFalse,
    );
  });
}
