import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/from_outside.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/draft_input.dart';
import '../../../support/on_fake_time.dart';

const _account = ServerConfig(
  id: 'harbour',
  name: 'Harbour',
  url: 'https://harbour.example.test',
);

final class _Storage implements OptimizedStorageService {
  /// The default as the run before kept it.
  static Model? kept;

  @override
  Future<List<Model>> getLocalModels() async => _listed;
  List<Model> _listed = const [];
  @override
  Future<void> saveLocalModels(List<Model> models) async => _listed = models;
  @override
  Future<Model?> getLocalDefaultModel() async => kept;
  @override
  Future<void> saveLocalDefaultModel(Model? model) async => kept = model;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// Offers three models, and says which is the account's default.
final class _Server implements HttpClientAdapter {
  String standard = 'harbour-desk';

  /// What the folder says of itself.
  Map<String, Object?>? folder;

  /// While set, the account's settings, a folder's and the server's are not answered.
  Completer<void>? held;

  /// The same for a folder alone.
  Completer<void>? heldFolder;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final Object body;
    if (options.path == '/api/models') {
      body = {
        'data': [
          for (final (id, name) in [
            ('storm-desk', 'Storm desk'),
            ('harbour-desk', 'Harbour desk'),
            ('night-desk', 'Night desk'),
          ])
            {'id': id, 'name': name},
        ],
      };
    } else {
      final said = standard;
      final ofFolder = options.path.contains('/folders/') ? heldFolder : null;
      await (ofFolder ?? held)?.future;
      body = options.path.contains('/user/settings')
          ? {
              'ui': {
                'models': [said],
              },
            }
          : options.path.contains('/folders/log')
          ? {'id': 'log', 'name': 'Log', 'data': folder}
          : const <String, Object>{};
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _NoHermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this.models);
  final List<Model> models;
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: models);
  @override
  Future<void> refresh() async {}
}

final class _Settings extends AppSettingsNotifier {
  _Settings(this.chosen);
  final String? chosen;
  @override
  AppSettings build() => AppSettings(defaultModel: chosen);
  void choose(String? id) => state = AppSettings(defaultModel: id);
}

/// New Chat pressed in a chat on another model than the usual one, by an account
/// whose server is slow to say which that is.
void main() {
  late _Server server;
  late AppDatabase database;
  late DraftInput box;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    server = _Server();
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    addTearDown(PreferencesStore.debugReset);
    addTearDown(() => _Storage.kept = null);
  });

  Future<ProviderContainer> app({String? chosen}) async {
    final workers = WorkerManager();
    final registry = DirectModelRegistry();
    final reef = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'rig',
        name: 'Rig',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://rig.example.test/v1',
      ),
      [DirectRemoteModel(id: 'reef', name: 'Reef')],
    );
    final api = ApiService(serverConfig: _account, workerManager: workers);
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    final c = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_Preferred.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _account),
        apiServiceProvider.overrideWithValue(api),
        appSettingsProvider.overrideWith(() => _Settings(chosen)),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        ...openWebUiStorageOpenOverrides(database: database),
        hermesConfigProvider.overrideWith(_NoHermes.new),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(() => _Discovery(reef)),
      ],
    );
    box = DraftInput();
    final binding = ComposerDraftBinding(
      box,
      onFailure: (_, _) {},
      boxes: c.read(messageBoxesProvider),
    );
    addTearDown(() {
      binding.dispose();
      c.dispose();
      api.dispose();
      workers.dispose();
    });
    await c.read(activeServerProvider.future);
    c.read(openWebUiCertifiedDatabaseServerProvider.notifier).set(_account.id);
    c
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(modelsProvider, (_, _) {})
      ..listen(selectedModelProvider, (_, _) {})
      ..listen(defaultModelProvider, (_, _) {})
      ..listen(defaultModelSettingSelectionProvider, (_, _) {})
      ..listen(
        composerDraftContextProvider,
        (_, context) => binding.bind(context),
        fireImmediately: true,
      );
    await c.read(modelsProvider.future);
    return c;
  }

  String? shown(ProviderContainer c) => c.read(selectedModelProvider)?.name;

  void openChatOn(ProviderContainer c, String model) => c
      .read(activeConversationProvider.notifier)
      .set(
        withChatStorageProvenance(
          Conversation(
            id: 'gale',
            title: 'Gale warnings',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: model,
          ),
          ChatStorageKind.openWebUi,
        ),
      );

  /// Which model a message sent now goes to; null while that is waited for.
  Future<String?> sentNow(ProviderContainer c) async {
    String? to;
    final send = () async {
      final taken = await takeModelForSend(
        c,
        captureChatSendOwner(c),
        stillSends: () => true,
      );
      if (taken != ModelForSend.taken) return;
      to = (await chatTurnModel(c, null))?.name;
    }();
    unawaited(send);
    await pumpEventQueue();
    return to;
  }

  /// The app knows the usual one, a chat on Storm desk is open, and the server
  /// is slow from now on.
  Future<ProviderContainer> inAChat() async {
    final c = await app();
    await c.read(defaultModelProvider.future);
    check(shown(c)).equals('Harbour desk');
    openChatOn(c, 'storm-desk');
    await pumpEventQueue();
    check(shown(c)).equals('Storm desk');
    server.held = Completer<void>();
    return c;
  }

  Future<void> answered() async {
    server.held!.complete();
    server.held = null;
    await pumpEventQueue();
  }

  for (final (how, press) in <(String, void Function(ProviderContainer))>[
    ('pressed in the app', startNewChat),
    (
      'from a widget, a quick action or a share',
      (c) => c.read(fromOutsideProvider).openNewChat(),
    ),
  ]) {
    test('New Chat $how names the usual model at once, and a message sent at '
        'once goes to it', () async {
      final c = await inAChat();
      press(c);
      check(shown(c)).equals('Harbour desk');
      check(await sentNow(c)).equals('Harbour desk');
      await answered();
      check(shown(c)).equals('Harbour desk');
    });
  }

  test('nothing being known yet, it names none, and a message waits for the '
      'answer', () async {
    server.held = Completer<void>();
    final c = await app();
    openChatOn(c, 'storm-desk');
    await pumpEventQueue();
    startNewChat(c);
    check(shown(c)).isNull();
    check(await sentNow(c)).isNull();
    await answered();
    check(shown(c)).equals('Harbour desk');
  });

  test(
    'right after a start, the usual one of the run before is known',
    () async {
      _Storage.kept = const Model(id: 'harbour-desk', name: 'Harbour desk');
      addTearDown(() => _Storage.kept = null);
      server.held = Completer<void>();
      server.standard = 'night-desk';
      final c = await app();
      openChatOn(c, 'storm-desk');
      await pumpEventQueue();
      startNewChat(c);
      check(shown(c)).equals('Harbour desk');
      await answered();
      check(shown(c)).equals('Night desk');
    },
  );

  test(
    "a Default Model of Settings that is gone gives way to the server's",
    () async {
      final c = await app(chosen: 'retired-desk');
      startNewChat(c);
      await pumpEventQueue();
      check(shown(c)).equals('Harbour desk');
    },
  );

  test('a model picked in the chat before is not the usual one', () async {
    final c = await inAChat();
    chooseModelByHand(
      c,
      c.read(modelsProvider).value!.singleWhere((m) => m.id == 'night-desk'),
    );
    // Read again meanwhile, as when the app is back in front.
    await c.read(modelsProvider.notifier).refresh();
    await pumpEventQueue();
    startNewChat(c);
    check(shown(c)).equals('Harbour desk');
  });

  test(
    'the Default Model of Settings is there at once, a Direct one, too',
    () async {
      final c = await inAChat();
      final reef = c
          .read(modelsProvider)
          .value!
          .singleWhere((model) => model.name == 'Reef');
      for (final (id, name) in [
        ('night-desk', 'Night desk'),
        (reef.id, 'Reef'),
      ]) {
        (c.read(appSettingsProvider.notifier) as _Settings).choose(id);
        openChatOn(c, 'storm-desk');
        await pumpEventQueue();
        // Nor does one picked there come before it.
        chooseModelByHand(
          c,
          c
              .read(modelsProvider)
              .value!
              .singleWhere((m) => m.id == 'harbour-desk'),
        );
        startNewChat(c);
        check(shown(c)).equals(name);
      }
      // Automatic again: what was the usual one before says nothing.
      (c.read(appSettingsProvider.notifier) as _Settings).choose(null);
      openChatOn(c, 'storm-desk');
      await pumpEventQueue();
      startNewChat(c);
      check(shown(c)).isNull();
    },
  );

  group('where the server names another by now,', () {
    late ProviderContainer c;
    setUp(() async {
      c = await inAChat();
      server.standard = 'night-desk';
      startNewChat(c);
      await pumpEventQueue();
      check(shown(c)).equals('Harbour desk');
    });

    Future<void> theNextChatHasIt() async {
      box.replacePlainText('');
      startNewChat(c);
      check(shown(c)).equals('Night desk');
    }

    test('a chat nothing was done in takes it', () async {
      await answered();
      check(shown(c)).equals('Night desk');
    });

    test('one with words in it stays, and the next has it', () async {
      box.replacePlainText('When does it blow over?');
      await answered();
      check(shown(c)).equals('Harbour desk');
      check(await sentNow(c)).equals('Harbour desk');
      await theNextChatHasIt();
    });

    test(
      'one with a model picked stays on that, and the next has it',
      () async {
        chooseModelByHand(
          c,
          c
              .read(modelsProvider)
              .value!
              .singleWhere((m) => m.id == 'storm-desk'),
        );
        await answered();
        check(shown(c)).equals('Storm desk');
        await theNextChatHasIt();
      },
    );

    test('one whose first message is on its way stays', () async {
      c
          .read(chatMessagesProvider.notifier)
          .addMessage(
            ChatMessage(
              id: 'question',
              role: 'user',
              content: 'When does it blow over?',
              timestamp: DateTime.utc(2026),
            ),
          );
      await answered();
      check(shown(c)).equals('Harbour desk');
    });
  });

  group('where the server takes four seconds to name another, one more than '
      'it is waited for,', () {
    late ProviderContainer c;

    /// New Chat, on what the device kept, and then [meanwhile] until the answer
    /// has come.
    void slowly(Future<void> Function() meanwhile, String then) =>
        onFakeTime(() async {
          _Storage.kept = const Model(id: 'harbour-desk', name: 'Harbour desk');
          c = await inAChat();
          server.standard = 'night-desk';
          final slow = server.held!;
          startNewChat(c);
          unawaited(Future.delayed(const Duration(seconds: 4), slow.complete));
          await Future<void>.delayed(const Duration(milliseconds: 3500));
          check(shown(c)).equals('Harbour desk');
          await meanwhile();
          await Future<void>.delayed(const Duration(seconds: 1));
          check(shown(c)).equals(then);

          // Whatever became of that one, the next has it.
          box.replacePlainText('');
          openChatOn(c, 'storm-desk');
          await Future<void>.delayed(const Duration(milliseconds: 1));
          startNewChat(c);
          check(shown(c)).equals('Night desk');
          await Future<void>.delayed(const Duration(seconds: 5));
          check(shown(c)).equals('Night desk');
          check(_Storage.kept?.name).equals('Night desk');
        });

    test('a chat nothing was done in takes it all the same', () {
      slowly(() async {}, 'Night desk');
    });

    test('one with words in it stays', () {
      slowly(
        () async => box.replacePlainText('When does it blow over?'),
        'Harbour desk',
      );
    });

    test('one with a model picked stays on that', () {
      slowly(
        () async => chooseModelByHand(
          c,
          c
              .read(modelsProvider)
              .value!
              .singleWhere((m) => m.id == 'storm-desk'),
        ),
        'Storm desk',
      );
    });

    test('another chat opened meanwhile stays on its own', () {
      slowly(() async => openChatOn(c, 'storm-desk'), 'Storm desk');
    });

    test('a Default Model chosen in Settings meanwhile is not undone', () {
      onFakeTime(() async {
        _Storage.kept = const Model(id: 'harbour-desk', name: 'Harbour desk');
        c = await inAChat();
        server.standard = 'night-desk';
        final slow = server.held!;
        startNewChat(c);
        await Future<void>.delayed(const Duration(milliseconds: 3500));
        (c.read(appSettingsProvider.notifier) as _Settings).choose(
          'storm-desk',
        );
        await Future<void>.delayed(const Duration(milliseconds: 1));
        slow.complete();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(shown(c)).equals('Storm desk');
        startNewChat(c);
        check(shown(c)).equals('Storm desk');
      });
    });

    test('a second New Chat, asked for before it came, has it and does not go '
        'back', () {
      slowly(() async {
        server.held = Completer<void>();
        unawaited(
          Future.delayed(const Duration(seconds: 4), server.held!.complete),
        );
        startNewChat(c);
        check(shown(c)).equals('Harbour desk');
        await Future<void>.delayed(const Duration(seconds: 1));
        // The first answer.
        check(shown(c)).equals('Night desk');
        // The second has been waited for by now.
        await Future<void>.delayed(const Duration(milliseconds: 2200));
      }, 'Night desk');
    });
  });

  group('in a folder', () {
    Future<void> folder(Map<String, Object?>? data) =>
        database.foldersDao.replaceServerFolders([
          {
            'id': 'log',
            'name': 'Log',
            'created_at': 1,
            'updated_at': 1,
            'data': data,
          },
        ]);

    for (final (what, data, first)
        in <(String, Map<String, Object?>?, String?)>[
          (
            'with a model of its own names that at once',
            {
              'model_ids': ['night-desk'],
            },
            'Night desk',
          ),
          (
            'known to have none names the usual one',
            {'model_ids': []},
            'Harbour desk',
          ),
          ('of which nothing is known names none', null, null),
        ]) {
      test('a new chat $what', () async {
        server.folder = data;
        await folder(data);
        final c = await inAChat();
        await c.read(foldersProvider.future);
        c.read(pendingFolderIdProvider.notifier).set('log');
        c.read(activeConversationProvider.notifier).clear();
        unawaited(restoreFolderDraftModel(c, 'log'));
        check(shown(c)).equals(first);
        await answered();
        check(shown(c)).equals(first ?? 'Harbour desk');

        // What it said is known from then on.
        openChatOn(c, 'storm-desk');
        await pumpEventQueue();
        server.held = Completer<void>();
        c.read(activeConversationProvider.notifier).clear();
        unawaited(restoreFolderDraftModel(c, 'log'));
        check(shown(c)).equals(first ?? 'Harbour desk');
      });
    }

    for (final written in [false, true]) {
      test(
        'whose own model is gone by now, a new chat '
        '${written ? 'with words stays on it' : 'takes the usual one'}',
        () async {
          await folder({
            'model_ids': ['night-desk'],
          });
          server.folder = {'model_ids': <String>[]};
          final c = await inAChat();
          await c.read(foldersProvider.future);
          c.read(pendingFolderIdProvider.notifier).set('log');
          c.read(activeConversationProvider.notifier).clear();
          unawaited(restoreFolderDraftModel(c, 'log'));
          check(shown(c)).equals('Night desk');
          await pumpEventQueue();
          if (written) box.replacePlainText('When does it blow over?');
          await answered();
          check(shown(c)).equals(written ? 'Night desk' : 'Harbour desk');
        },
      );
    }

    test('a default answered meanwhile does not have the folder change the '
        'model under words written since', () async {
      await folder({
        'model_ids': ['night-desk'],
      });
      server.folder = {
        'model_ids': ['storm-desk'],
      };
      final c = await inAChat();
      await c.read(foldersProvider.future);
      final slow = server.heldFolder = Completer<void>();
      server.held!.complete();
      server.held = null;
      c.read(pendingFolderIdProvider.notifier).set('log');
      c.read(activeConversationProvider.notifier).clear();
      unawaited(restoreFolderDraftModel(c, 'log'));
      check(shown(c)).equals('Night desk');
      c.invalidate(defaultModelProvider);
      await c.read(defaultModelProvider.future);
      check(shown(c)).equals('Night desk');
      box.replacePlainText('When does it blow over?');
      slow.complete();
      await pumpEventQueue();
      check(shown(c)).equals('Night desk');
    });

    // Asked for in the chat before, or once the new one is there, as with each
    // new list. The server names it in time, or after the three seconds it is
    // waited for; or it doesn't, and the one the device kept is taken then.
    for (final before in [true, false]) {
      for (final (how, after) in [
        ('in time', 2000),
        ('late', 3500),
        ('never', 0),
      ]) {
        for (final own in ['storm-desk', null]) {
          test('that has not said its model yet, ${own ?? 'none'}, a default '
              'asked for ${before ? 'before' : 'since'} and answered $how is '
              'not shown before it has', () {
            onFakeTime(() async {
              if (how != 'in time') {
                _Storage.kept = const Model(
                  id: 'harbour-desk',
                  name: 'Harbour desk',
                );
              }
              server.folder = {
                'model_ids': [?own],
              };
              await folder(null);
              final c = await app();
              openChatOn(c, 'storm-desk');
              await c.read(foldersProvider.future);
              await Future<void>.delayed(const Duration(milliseconds: 1));
              server.standard = 'night-desk';
              final late = server.held = Completer<void>();
              final slow = server.heldFolder = Completer<void>();
              void ask() {
                c.invalidate(defaultModelProvider);
                unawaited(c.read(defaultModelProvider.future));
              }

              if (before) ask();
              await Future<void>.delayed(const Duration(milliseconds: 1));
              c.read(pendingFolderIdProvider.notifier).set('log');
              c.read(activeConversationProvider.notifier).clear();
              unawaited(restoreFolderDraftModel(c, 'log'));
              check(shown(c)).isNull();
              if (!before) ask();
              if (after > 0) {
                unawaited(
                  Future.delayed(Duration(milliseconds: after), late.complete),
                );
              }
              await Future<void>.delayed(const Duration(milliseconds: 3800));
              check(c.read(folderModelLookupProvider)).isNotNull();
              check(shown(c)).isNull();
              box.replacePlainText('When does it blow over?');
              slow.complete();
              await Future<void>.delayed(const Duration(milliseconds: 100));
              final usual = after == 0 ? 'Harbour desk' : 'Night desk';
              check(shown(c)).equals(own == null ? usual : 'Storm desk');
              // A message waits for the server's word as long as ever.
              await Future<void>.delayed(kFolderModelWait);
              check(await sentNow(c)).equals(shown(c));
              if (after == 0) late.complete();
            });
          });
        }
      }
    }

    test('whose model was changed here since names that one', () async {
      await folder({
        'model_ids': ['night-desk'],
      });
      server.folder = {
        'model_ids': ['night-desk'],
      };
      final c = await inAChat();
      c.listen(foldersProvider, (_, _) {});
      await c.read(foldersProvider.future);
      Future<void> opens() async {
        c.read(pendingFolderIdProvider.notifier).set('log');
        c.read(activeConversationProvider.notifier).clear();
        unawaited(restoreFolderDraftModel(c, 'log'));
      }

      await opens();
      await answered();
      check(shown(c)).equals('Night desk');

      openChatOn(c, 'harbour-desk');
      server.held = Completer<void>();
      await folder({
        'model_ids': ['storm-desk'],
      });
      await pumpEventQueue();
      check(c.read(foldersProvider).value!.single.projectModelIds)
          .deepEquals(['storm-desk']);
      await opens();
      check(shown(c)).equals('Storm desk');
      check(await sentNow(c)).equals('Storm desk');
      server.held!.complete();
      server.held = null;
      await pumpEventQueue();
    });

    test('without a model of its own, a default answered meanwhile does not '
        'come under words written since', () async {
      await folder({'model_ids': []});
      server.folder = {'model_ids': <String>[]};
      final c = await inAChat();
      await c.read(foldersProvider.future);
      final slow = server.heldFolder = Completer<void>();
      server.standard = 'night-desk';
      c.read(pendingFolderIdProvider.notifier).set('log');
      c.read(activeConversationProvider.notifier).clear();
      unawaited(restoreFolderDraftModel(c, 'log'));
      check(shown(c)).equals('Harbour desk');
      await pumpEventQueue();
      box.replacePlainText('When does it blow over?');
      c.invalidate(defaultModelProvider);
      final asked = c.read(defaultModelProvider.future);
      await answered();
      await asked;
      check(shown(c)).equals('Harbour desk');
      slow.complete();
      await pumpEventQueue();
      check(shown(c)).equals('Harbour desk');
    });
  });
}
