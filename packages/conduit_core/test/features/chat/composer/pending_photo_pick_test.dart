import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        hermesActiveConnectionIdProvider,
        hermesCapabilitiesProvider,
        hermesConnectionsProvider;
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
const _blind = Model(
  id: 'heron',
  name: 'Heron',
  metadata: {
    'info': {
      'meta': {
        'capabilities': {'vision': false},
      },
    },
  },
);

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

/// A provider's own ref, as the app's recovery has.
final _ref = Provider<Ref>((ref) => ref);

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
    Future<HermesCapabilities>? hermesAnswer,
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
        hermesActiveConnectionIdProvider.overrideWithValue('shed'),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async =>
              await hermesAnswer ?? const HermesCapabilities(inputImages: true),
        ),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: 'shed',
            name: 'Shed',
            documentTrustPrincipalId: 'wren',
            baseUrl: 'https://hermes.example.com',
          ),
        ]),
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
    await PendingPhotoPick.note(PendingPhotoPick.capture(before.read));
    before.dispose();
  }

  /// The recovery in [after], as the app runs it. Whether the message box is
  /// the pick's in the end.
  Future<bool> comeBack(ProviderContainer after, {LaunchHold? hold}) async {
    final pick = PendingPhotoPick.left()!;
    final ref = after.read(_ref);
    await after.read(activeServerProvider.future);
    if (!await pick.accountReady(ref, timeout: Duration.zero)) return false;
    await pick.show(ref, hold ?? LaunchHold(), after.read(_selection.notifier));
    return pick.isShown(after.read);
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
    ('its model takes no pictures any more', () => run(models: [_blind])),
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

  /// Recovery held up at each of its waits: a new chat's model, a saved
  /// chat's, and the saved chat itself.
  final waits =
      <
        String,
        (Conversation?, ProviderContainer Function(Completer<Conversation>))
      >{
        'a new chat\'s model loads': (
          null,
          (gate) => run(selected: _finch, modelLoad: gate.future),
        ),
        'a saved chat\'s model loads': (
          _chat('harbour'),
          (gate) => run(selected: _finch, modelLoad: gate.future),
        ),
        'the saved chat loads': (
          _chat('harbour'),
          (gate) => run(selected: _finch, chatLoad: gate.future),
        ),
      };
  for (final MapEntry(key: name, value: (picked, launch)) in waits.entries) {
    test('nothing changes once the hold ends while $name', () async {
      await closedBehindPicker(run(active: picked));
      final gate = Completer<Conversation>();
      final after = launch(gate);
      final hold = LaunchHold();
      final back = comeBack(after, hold: hold);
      await pumpEventQueue();

      hold.end();
      // Loading ends with the hold, not with the load.
      expect(after.read(isLoadingConversationProvider), isFalse);
      gate.complete(_chat('harbour'));

      expect(await back, isFalse);
      expect(shownChat(after), isNull);
      expect(after.read(selectedModelProvider)?.id, 'finch');
      expect(after.read(isManualModelSelectionProvider), isFalse);
    });
  }

  test('a chat being opened as the app starts is left to open', () async {
    await closedBehindPicker(run(active: _chat('harbour')));
    final models = Completer<void>();
    final after = run(modelLoad: models.future);
    final back = comeBack(after);
    await pumpEventQueue();
    final opening = after.read(_selection.notifier).select(_chat('pier'));
    models.complete();

    expect(await back, isFalse);
    await opening;
    expect(shownChat(after), 'pier');
  });

  test('nothing changes once the hold ends while Hermes is asked', () async {
    final hermes = hermesSyntheticModel(name: 'Shed');
    await closedBehindPicker(run(selected: hermes));
    final asked = Completer<HermesCapabilities>();
    final after = run(
      selected: _finch,
      models: [_finch, hermes],
      hermesAnswer: asked.future,
    );
    final hold = LaunchHold();
    final back = comeBack(after, hold: hold);
    await pumpEventQueue();
    hold.end();
    asked.complete(const HermesCapabilities(inputImages: true));

    expect(await back, isFalse);
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  test('a new Hermes chat comes back over another startup model', () async {
    final hermes = hermesSyntheticModel(name: 'Shed');
    await closedBehindPicker(run(selected: hermes));
    final after = run(selected: _finch, models: [_finch, hermes]);

    expect(await comeBack(after), isTrue);
    expect(after.read(selectedModelProvider)?.id, hermes.id);
  });

  test('an account still loading after the restart is waited for', () async {
    await closedBehindPicker(run());
    final after = run();
    final pick = PendingPhotoPick.left()!;

    // Its server is not read yet, so the account is not known at first.
    fakeAsync((async) {
      bool? ready;
      pick.accountReady(after.read(_ref)).then((value) => ready = value);
      expect(ready, isNull);
      async.elapse(const Duration(seconds: 1));
      expect(ready, isTrue);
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

    expect(PendingPhotoPick.left(), isNull);
  });

  /// The preferences' disk refuses every write for as long as [refuses].
  void disk({required bool Function() refuses}) =>
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, _, _) async => refuses() ? false : null,
      );

  test('a picker does not open over a note that cannot be replaced', () async {
    var full = false;
    disk(refuses: () => full);
    final container = run(active: _chat('harbour'));
    await container.read(activeServerProvider.future);
    final pick = PendingPhotoPick.capture(container.read)!;
    await PendingPhotoPick.note(pick);
    full = true;

    await expectLater(PendingPhotoPick.note(null), throwsStateError);
    await expectLater(PendingPhotoPick.note(pick), throwsStateError);
    full = false;
    await PendingPhotoPick.note(null);
    full = true;

    // Nothing is left to mistake a photo for.
    await PendingPhotoPick.note(null);
    await PendingPhotoPick.note(pick);
    expect(PendingPhotoPick.left(), isNull);
    full = false;
    await PendingPhotoPick.note(null);
  });

  test('a wait for a box never shown ends by itself, or with the app', () async {
    for (final (chat, wait) in [
      (null, const Duration(minutes: 10)),
      (_chat('harbour'), const Duration(hours: 24)),
    ]) {
      await closedBehindPicker(run(active: chat));
      final after = run(selected: _finch);
      final left = PendingPhotoPick.left()!;
      fakeAsync((async) {
        var over = 0;
        Provider<void> waiting() => Provider<void>((ref) {
          left.shown(ref).then((_) => over++);
        });
        final closed = waiting();
        after
          ..read(closed)
          ..read(waiting());
        async.flushMicrotasks();
        expect(over, 0);

        after.invalidate(closed);
        async.elapse(wait - const Duration(minutes: 1));
        expect(over, 1);
        async.elapse(const Duration(minutes: 1, seconds: 1));
        expect(over, 2);
      });
    }
  });

  test('what was remembered stays for a day', () async {
    final opened = DateTime.utc(2026, 3, 4, 12);
    PendingPhotoPick? left(Duration later) =>
        withClock(Clock.fixed(opened.add(later)), PendingPhotoPick.left);
    await withClock(
      Clock.fixed(opened),
      () => closedBehindPicker(run(active: _chat('harbour'))),
    );

    expect(left(const Duration(hours: 1))?.chatId, 'harbour');
    expect(left(const Duration(hours: 23))?.chatId, 'harbour');
    expect(left(const Duration(hours: 25)), isNull);
    expect(
      PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick),
      isFalse,
    );
  });
}
