import 'package:clock/clock.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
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
  _Models(this.models);
  final List<Model> models;
  @override
  Future<List<Model>> build() async => models;
}

class _Temporary extends TemporaryChatEnabled {
  _Temporary(this.on);
  final bool on;
  @override
  bool build() => on;
}

final _ref = Provider<Ref>((ref) => ref);

Conversation _chat(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Example',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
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

  /// One run of the app.
  ProviderContainer run({
    String account = 'red',
    String user = 'wren',
    bool ready = true,
    Conversation? active,
    Model? selected = _heron,
    List<Model> models = const [_heron, _finch],
    bool temporary = false,
  }) {
    final container = ProviderContainer(
      overrides: [
        chatEntryReadyProvider.overrideWithValue(ready),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        activeServerProvider.overrideWith(
          (ref) async => ServerConfig(
            id: account,
            name: account,
            url: 'https://$account.example.com',
          ),
        ),
        currentUserProvider2.overrideWithValue(
          User(
            id: user,
            username: user,
            email: '$user@example.com',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        appDatabaseProvider.overrideWithValue(database),
        apiServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(() => _Active(active)),
        selectedModelProvider.overrideWith(() => _Selected(selected)),
        modelsProvider.overrideWith(() => _Models(models)),
        temporaryChatEnabledProvider.overrideWith(() => _Temporary(temporary)),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  /// Opens a picker in [before] and has the app close behind it.
  Future<void> closedBehindPicker(ProviderContainer before) async {
    await before.read(activeServerProvider.future);
    await PendingPhotoPick.capture(before.read)?.remember();
    before.dispose();
  }

  Future<bool> comeBack(
    ProviderContainer after, {
    bool chatOpens = true,
    List<String>? asked,
  }) async {
    final pick = PendingPhotoPick.take()!;
    await after.read(activeServerProvider.future);
    return returnToPhotoPick(
      after.read(_ref),
      pick,
      timeout: Duration.zero,
      openChat: (chat) async {
        asked?.add(chat.id);
        if (chatOpens) {
          after.read(activeConversationProvider.notifier).set(chat);
        }
        return chatOpens;
      },
    );
  }

  test('a saved chat is opened again, with the model it had', () async {
    await closedBehindPicker(run(active: _chat('harbour'), selected: _finch));
    final after = run();

    expect(await comeBack(after), isTrue);
    expect(after.read(activeConversationProvider)?.id, 'harbour');
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  test('a new chat comes back without opening one', () async {
    await closedBehindPicker(run(selected: _finch));
    final asked = <String>[];
    final after = run();

    expect(await comeBack(after, asked: asked), isTrue);
    expect(asked, isEmpty);
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  for (final (name, after, opens)
      in <(String, ProviderContainer Function(), bool)>[
        ('another account is in use', () => run(account: 'blue'), true),
        (
          'another user signed in on the server',
          () => run(user: 'crane'),
          true,
        ),
        ('signed out', () => run(ready: false), true),
        ('the chat is gone', run, false),
        (
          'another chat was opened meanwhile',
          () => run(active: _chat('pier')),
          true,
        ),
        ('its model is no longer offered', () => run(models: [_finch]), true),
        ('a temporary chat was started', () => run(temporary: true), true),
      ]) {
    test('nothing comes back when $name', () async {
      await closedBehindPicker(run(active: _chat('harbour')));

      expect(await comeBack(after(), chatOpens: opens), isFalse);
    });
  }

  test('a chat of another account is never asked for', () async {
    await closedBehindPicker(run(active: _chat('harbour')));
    final asked = <String>[];

    await comeBack(run(account: 'blue'), asked: asked);

    expect(asked, isEmpty);
  });

  test('a model picked since the restart stays, without the photo', () async {
    await closedBehindPicker(run(active: _chat('harbour')));
    final after = run(selected: _finch);
    after.read(isManualModelSelectionProvider.notifier).set(true);

    expect(await comeBack(after), isFalse);
    expect(after.read(selectedModelProvider)?.id, 'finch');
  });

  test('an account still loading after the restart is waited for', () async {
    await closedBehindPicker(run(active: _chat('harbour')));
    final after = run();
    final pick = PendingPhotoPick.take()!;

    // Its server is not read yet, so the account is not known at first.
    fakeAsync((async) {
      bool? shown;
      returnToPhotoPick(
        after.read(_ref),
        pick,
        openChat: (chat) async {
          after.read(activeConversationProvider.notifier).set(chat);
          return true;
        },
      ).then((value) => shown = value);
      async.elapse(const Duration(seconds: 1));
      expect(shown, isTrue);
    });
  });

  test('a temporary chat remembers nothing', () async {
    await closedBehindPicker(run(temporary: true));

    expect(PendingPhotoPick.take(), isNull);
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
