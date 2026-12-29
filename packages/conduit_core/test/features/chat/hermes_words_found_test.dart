/// What was written for a new chat with a Hermes agent, after the next start.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/hermes_words_found.dart';
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _default = Model(id: 'harbour-default', name: 'Harbour default');
const _other = Model(id: 'other', name: 'Another');

const _harbour = HermesConfig(
  enabled: true,
  name: 'Harbour',
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
  sessionKey: 'memory',
  connectionId: 'harbour',
);

HermesConnectionProfile _profile(String id) => HermesConnectionProfile(
  id: id,
  name: id,
  documentTrustPrincipalId: 'principal-$id',
  baseUrl: 'https://$id.example',
);

final class _Config extends HermesConfigController {
  _Config(this.config);
  final HermesConfig config;

  @override
  HermesConfig build() => config;

  void read(HermesConfig config) => state = config;

  @override
  List<HermesConnectionProfile> get connections => [
    _profile('harbour'),
    _profile('island'),
  ];

  @override
  String documentTrustPrincipalId() => 'principal-${config.connectionId}';
}

final _signedIn = NotifierProvider<_SignedIn, bool>(_SignedIn.new);

final class _SignedIn extends Notifier<bool> {
  @override
  bool build() => false;
  void set() => state = true;
}

final class _Models extends Models {
  _Models(this.listed);
  final Future<List<Model>> listed;
  @override
  Future<List<Model>> build() => listed;
}

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _Storage implements OptimizedStorageService {
  @override
  Future<List<Model>> getLocalModels() async => const [];

  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _OpenAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  late AppDatabase onDevice;
  late AppDatabase account;
  late ProviderContainer app;
  late Completer<List<Model>> models;

  /// The app is started, up to where its start list is held.
  void start({
    HermesConfig hermes = _harbour,
    bool temporary = false,
    bool late = false,
    bool signedIn = true,
  }) {
    models = Completer();
    if (!late) models.complete(const [_default, _other]);
    app = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_Preferred.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        chatEntryReadyProvider.overrideWith(
          (ref) => signedIn || ref.watch(_signedIn),
        ),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'home',
            name: 'Home',
            url: 'https://owui.example',
          ),
        ),
        openWebUiDatabaseAccessProvider.overrideWith(_OpenAccess.new),
        appDatabaseProvider.overrideWithValue(account),
        directLocalDatabaseProvider.overrideWithValue(onDevice),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(
          AppSettings(
            defaultModel: _default.id,
            temporaryChatByDefault: temporary,
          ),
        ),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        modelsProvider.overrideWith(() => _Models(models.future)),
        hermesConfigProvider.overrideWith(() => _Config(hermes)),
      ],
    );
    app
      ..listen(selectedModelProvider, (_, _) {})
      ..read(defaultModelProvider.future).ignore();
  }

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }
  }

  /// Where a new chat's words are kept with [model].
  ComposerDraftContext box(Model model) => resolveComposerDraftContext(
    app.read,
    active: null,
    selected: model,
    pendingFolderId: null,
    temporaryEnabled: false,
  );
  final agent = hermesSyntheticModel(name: 'Harbour');
  String written(String words) => jsonEncode({'v': 1, 'text': words});

  Future<void> write(Model model, String words) async {
    final at = box(model);
    await at.store!.save(at.scope, at.chatId, written(words));
  }

  /// The last run wrote [before], and the app is started again.
  Future<void> startAfter(
    Future<void> Function() before, {
    HermesConfig hermes = _harbour,
    bool temporary = false,
    bool late = false,
  }) async {
    start();
    await settle();
    await before();
    app.dispose();
    start(hermes: hermes, temporary: temporary, late: late);
    app.listen(hermesWordsFoundProvider, (_, _) {});
  }

  String? shown() => app.read(selectedModelProvider)?.id;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    onDevice = AppDatabase(NativeDatabase.memory());
    account = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    app.dispose();
    await onDevice.close();
    await account.close();
    PreferencesStore.debugReset();
  });

  Future<void> record(Model model, {bool heard = true}) async {
    final at = box(model);
    final writer = await at.store!.recordings.begin(
      id: 'recording-${model.id}',
      scope: at.scope,
      chatId: at.chatId,
      onFailure: () {},
    );
    if (heard) writer.add(Uint8List(3200));
    await writer.close();
  }

  final file = const StoredComposerFile(
    id: 'file-1',
    name: 'tides.txt',
    size: 6,
    kept: 'kept-tides.txt',
  ).encode();

  for (final (what, before) in <(String, Future<void> Function())>[
    ('words', () => write(agent, 'When is it low?')),
    (
      'a file alone',
      () async {
        final at = box(agent);
        await at.store!.saveItems(at.scope, at.chatId, [file]);
      },
    ),
    ('a recording alone', () => record(agent)),
    (
      'words, and in New Chat a recording that heard nothing,',
      () async {
        await write(agent, 'When is it low?');
        await record(_default, heard: false);
      },
    ),
    (
      'a message that never got to Hermes',
      () => app
          .read(sentMessagesProvider)
          .keep(
            box(agent),
            'When is it low?',
            model: StoredComposerModel.undecided,
          )!
          .stored,
    ),
  ]) {
    test('$what waiting for the agent: New Chat opens on it, once', () async {
      await startAfter(before);
      await settle();
      check(shown()).equals(agent.id);
      check(app.read(composerDraftContextProvider).scope)
          .equals(box(agent).scope);

      startNewChat(app);
      await settle();
      check(shown()).equals(_default.id);
    });
  }

  test('the models of the account come later, and do not take that back',
      () async {
    await startAfter(() => write(agent, 'When is it low?'), late: true);
    await settle();
    check(shown()).equals(agent.id);
    models.complete(const [_default, _other]);
    await settle();
    check(shown()).equals(agent.id);
    // As when they are read again.
    app.invalidate(defaultModelProvider);
    await app.read(defaultModelProvider.future);
    check(shown()).equals(agent.id);
  });

  test('an account that comes long after the start changes nothing any more',
      () async {
    await startAfter(() => write(agent, 'When is it low?'));
    app.dispose();
    start(signedIn: false);
    final began = DateTime(2026);
    withClock(
      Clock.fixed(began),
      () => app.listen(hermesWordsFoundProvider, (_, _) {}),
    );
    await settle();
    await withClock(Clock.fixed(began.add(const Duration(minutes: 1))), () {
      app.read(_signedIn.notifier).set();
      return settle();
    });
    check(shown()).not((it) => it.equals(agent.id));
  });

  test('words in both places stay where they are', () async {
    await startAfter(() async {
      await write(agent, 'When is it low?');
      await write(_default, 'And high?');
    });
    await settle();
    check(shown()).equals(_default.id);
    for (final (model, words) in [
      (agent, 'When is it low?'),
      (_default, 'And high?'),
    ]) {
      final at = box(model);
      check(await at.store!.read(at.scope, at.chatId)).equals(written(words));
    }
  });

  test('a recording in New Chat stays on show', () async {
    await startAfter(() async {
      await write(agent, 'When is it low?');
      await record(_default);
    });
    await settle();
    check(shown()).equals(_default.id);
  });

  test('the key of the connection may come later in the start', () async {
    await startAfter(
      () => write(agent, 'When is it low?'),
      hermes: const HermesConfig(
        enabled: true,
        name: 'Harbour',
        baseUrl: 'https://hermes.example',
        connectionId: 'harbour',
      ),
    );
    await settle();
    check(shown()).equals(_default.id);
    (app.read(hermesConfigProvider.notifier) as _Config).read(_harbour);
    await settle();
    check(shown()).equals(agent.id);
  });

  test('Hermes switched on after the start changes nothing', () async {
    await startAfter(
      () => write(agent, 'When is it low?'),
      hermes: _harbour.copyWith(enabled: false),
    );
    await settle();
    (app.read(hermesConfigProvider.notifier) as _Config).read(_harbour);
    await settle();
    check(shown()).equals(_default.id);
  });

  for (final (what, hermes) in [
    (
      'another connection is the active one',
      const HermesConfig(
        enabled: true,
        name: 'Island',
        baseUrl: 'https://island.example',
        apiKey: 'key',
        connectionId: 'island',
      ),
    ),
    ('Hermes is switched off', _harbour.copyWith(enabled: false)),
  ]) {
    test('$what: nothing changes', () async {
      await startAfter(() => write(agent, 'When is it low?'), hermes: hermes);
      await settle();
      check(shown()).equals(_default.id);
    });
  }

  test('nothing waits: nothing changes', () async {
    await startAfter(() => write(agent, ' '));
    await settle();
    check(shown()).equals(_default.id);
  });

  test('a temporary chat by default stays one', () async {
    await startAfter(() => write(agent, 'When is it low?'), temporary: true);
    await settle();
    check(shown()).equals(_default.id);
  });

  for (final (what, act) in <(String, void Function())>[
    ('a model was picked', () => chooseModelByHand(app, _other)),
    (
      'a chat is open',
      () => app
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'kites',
              title: 'Kites',
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
          ),
    ),
    ('a link came', () => app.read(launchHoldProvider).end()),
    ('New Chat was pressed', () => startNewChat(app)),
    (
      'something was put into the box',
      () => app.read(prefilledInputTextProvider.notifier).add('Shared words'),
    ),
  ]) {
    test('$what meanwhile: nothing changes', () async {
      await startAfter(() => write(agent, 'When is it low?'));
      act();
      await settle();
      check(shown()).not((it) => it.equals(agent.id));
    });
  }
}
