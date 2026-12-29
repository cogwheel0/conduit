import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_session.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit_core/features/chat/providers/chat_reading_direction.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_refused_reads.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/last_interface_settings.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/fake_user_settings_server.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

/// Read again as for another route, which leaves it loading.
final _serverReads = NotifierProvider<_ServerReads, int>(_ServerReads.new);

class _ServerReads extends Notifier<int> {
  @override
  int build() => 0;

  void again() => state++;
}

void main() {
  group('the shared cases', () {
    final file = File('test/fixtures/dictation_auto_send.json');
    final cases = (jsonDecode(file.readAsStringSync()) as Map)['cases'] as List;
    for (final row in cases.cast<Map<String, dynamic>>()) {
      test(row['name'], () {
        check(
          sendsDictation(
            base: row['base'] as String?,
            text: row['text'] as String,
            cancelled: row['cancelled'] as bool,
            autoSend: row['autoSend'] as bool,
          ),
        ).equals(row['sends'] as bool);
      });
    }
  });

  group('a dictation that ended', () {
    final session = Object();
    final conversation = Object();
    ComposerDraftContext draft({String chatId = 'c1', Object? signIn}) =>
        ephemeralComposerDraftContext(
          scope: 'chat',
          chatId: chatId,
          session: signIn ?? session,
        );
    final spokenFor = (
      draft: draft(),
      conversation: conversation,
      modelId: 'heron' as String?,
      service: ModelService.of(
        const Model(id: 'heron', name: 'Heron'),
      ) as ModelService?,
    );

    Future<ComposerDictation> dictated({bool taken = true}) async {
      final run = ComposerDictation(
        origin: spokenFor.draft,
        base: 'Tomorrow:',
        baseText: 'Tomorrow:',
        apply: (_, _, _) async => taken,
        target: spokenFor,
      );
      await run.write('any herons?', (text) => text);
      return run;
    }

    const said = 'Tomorrow: any herons?';

    test('is sent, and not once it broke off', () async {
      final run = await dictated();
      check(run.sends(spokenFor, text: said, complete: true, autoSend: true))
          .isTrue();
      check(run.sends(spokenFor, text: said, complete: true, autoSend: false))
          .isFalse();
      run.noteFailure();
      check(run.sends(spokenFor, text: said, complete: true, autoSend: true))
          .isFalse();
    });

    test('is not sent while words were still being recognized', () async {
      final run = await dictated();
      check(run.sends(spokenFor, text: said, complete: false, autoSend: true))
          .isFalse();
    });

    test('is not sent when the box holds something else by now', () async {
      final run = await dictated();
      check(
        run.sends(
          spokenFor,
          text: '$said Or egrets?',
          complete: true,
          autoSend: true,
        ),
      ).isFalse();
      // Its words were not taken, as the box had been edited.
      final late = await dictated(taken: false);
      check(late.sends(spokenFor, text: said, complete: true, autoSend: true))
          .isFalse();
    });

    DictationTarget elsewhere({
      ComposerDraftContext? to,
      Object? opened,
      String modelId = 'heron',
      ModelService? service,
    }) => (
      draft: to ?? spokenFor.draft,
      conversation: opened ?? conversation,
      modelId: modelId,
      service: service ?? spokenFor.service,
    );
    test('is not sent when the box did not take its last words', () async {
      var taken = true;
      final run = ComposerDictation(
        origin: spokenFor.draft,
        base: 'Tomorrow:',
        baseText: 'Tomorrow:',
        apply: (_, _, _) async => taken,
        target: spokenFor,
      );
      await run.write('any herons', (text) => text);
      taken = false;
      await run.write('any herons, or egrets?', (text) => text);
      check(
        run.sends(
          spokenFor,
          text: 'Tomorrow: any herons',
          complete: true,
          autoSend: true,
        ),
      ).isFalse();
    });

    test('is not sent while there is no model to send to', () async {
      final nobody = (
        draft: spokenFor.draft,
        conversation: conversation,
        modelId: null as String?,
        service: null as ModelService?,
      );
      final run = ComposerDictation(
        origin: spokenFor.draft,
        base: '',
        baseText: '',
        apply: (_, _, _) async => true,
        target: nobody,
      );
      await run.write('Any herons?', (text) => text);
      check(
        run.sends(nobody, text: 'Any herons?', complete: true, autoSend: true),
      ).isFalse();
    });

    for (final (what, now) in [
      ('chat', elsewhere(to: draft(chatId: 'c2'))),
      ('account or sign-in', elsewhere(to: draft(signIn: Object()))),
      (
        'empty chat, a temporary one closed meanwhile',
        elsewhere(opened: Object()),
      ),
      ('model', elsewhere(modelId: 'egret')),
      (
        'model of the same id',
        elsewhere(service: ModelService.of(hermesSyntheticModel())),
      ),
    ]) {
      test('is not sent to another $what', () async {
        final run = await dictated();
        check(run.sends(now, text: said, complete: true, autoSend: true))
            .isFalse();
      });
    }
  });

  group('the setting', () {
    late FakeUserSettingsServer server;
    var kind = PrimaryAccountKind.openWebUi;
    var signedIn = true;

    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      kind = PrimaryAccountKind.openWebUi;
      signedIn = true;
      server = FakeUserSettingsServer({
        'ui': {'speechAutoSend': true, 'theme': 'dark'},
      });
    });

    const account = Model(id: 'heron', name: 'Heron');
    final registry = DirectModelRegistry();
    Model direct(DirectModelSource source) => registry
        .replaceProfileModels(
          DirectConnectionProfile(
            id: source.name,
            name: 'Rig',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://models.example.test/v1',
          ),
          [DirectRemoteModel(id: 'reef', name: 'Reef')],
          source: source,
          openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
        )
        .single;

    final rig = direct(DirectModelSource.device);

    // An Open WebUI account is there, unless [configured] is false. The
    // models and connections are still loading unless they are [listed].
    ProviderContainer open({
      Model? model = account,
      Conversation? chat,
      List<Model>? listed,
      Model? fallback,
      bool configured = true,
      HttpClientAdapter? adapter,
      Duration? Function(int retryCount, Object error)? retry,
      ApiService Function(Ref ref, ApiService api)? client,
    }) {
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      const config = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://chat.example',
      );
      final api = ApiService(
        serverConfig: config,
        workerManager: workers,
        authToken: 'token',
      )..dio.httpClientAdapter = adapter ?? server;
      final container = ProviderContainer(
        retry: retry ?? (_, _) => null,
        overrides: [
          selectedModelProvider.overrideWithValue(model),
          activeConversationProvider.overrideWithBuild((_, _) => chat),
          directModelRegistryProvider.overrideWithValue(registry),
          reviewerModeProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => _Models(listed)),
          directModelDiscoveryProvider.overrideWith(() => _Discovery(listed)),
          defaultModelProvider.overrideWith((ref) async => fallback),
          activeServerProvider.overrideWith((ref) async {
            ref.watch(_serverReads);
            return configured ? config : null;
          }),
          apiServiceProvider.overrideWith(
            (ref) => !configured ? null : client?.call(ref, api) ?? api,
          ),
          isAuthenticatedProvider2.overrideWith((ref) => signedIn),
          primaryAccountKindProvider.overrideWith((ref) => kind),
        ],
      );
      addTearDown(container.dispose);
      container.listen(dictationAutoSendProvider, (_, _) {});
      return container;
    }

    bool on(ProviderContainer container) =>
        container.read(dictationAutoSendProvider);
    Future<void> turnedOn(ProviderContainer container) {
      final seen = Completer<void>();
      container.listen(dictationAutoSendProvider, (_, on) {
        if (on && !seen.isCompleted) seen.complete();
      }, fireImmediately: true);
      return seen.future;
    }

    Future<void> set(
      ProviderContainer container,
      bool on, {
      required bool account,
    }) => container
        .read(dictationAutoSendProvider.notifier)
        .set(on, account: account);

    bool here(ProviderContainer container) =>
        container.read(appSettingsProvider).voiceAutoSendFinal;

    test(
      "is the account's, off until it is known, and written there",
      () async {
        final container = open();
        check(on(container)).isFalse();
        await turnedOn(container);

        await set(container, false, account: true);
        check(on(container)).isFalse();
        check(container.read(dictationAutoSendSwitchProvider))
            .equals((on: false, account: true));
        check(server.settings['ui'] as Map)
            .deepEquals({'speechAutoSend': false, 'theme': 'dark'});
        check(here(container)).isFalse();
      },
    );

    test('is the server\'s default where the account has none', () async {
      server
        ..settings = {'ui': <String, dynamic>{}}
        ..interfaceDefaults = {'speechAutoSend': true};
      await turnedOn(open());
    });

    test('switched off on the web, is off here once it is read anew, and what '
        'was read last counts until then', () async {
      final container = open();
      await turnedOn(container);
      server.settings = {
        'ui': {'speechAutoSend': false},
      };
      await pumpEventQueue();
      check(on(container)).isTrue();

      readAccountSwitchesAnew(container.invalidate);
      check(on(container)).isTrue();
      await pumpEventQueue();
      check(on(container)).isFalse();
    });

    test('the reading direction is the account\'s in its chats, and each '
        'paragraph\'s own in the others', () async {
      Future<ChatTextDirection> direction(Model model) async {
        final container = open(model: model);
        container.listen(chatReadingDirectionProvider, (_, _) {});
        await pumpEventQueue();
        return container.read(chatReadingDirectionProvider);
      }

      server.settings = {
        'ui': {'chatDirection': 'RTL'},
      };
      check(await direction(account)).equals(ChatTextDirection.rightToLeft);
      check(await direction(rig)).equals(ChatTextDirection.auto);
      server
        ..settings = {'ui': <String, dynamic>{}}
        ..interfaceDefaults = {'chatDirection': 'LTR'};
      check(await direction(account)).equals(ChatTextDirection.leftToRight);
    });

    test('the reading direction is what the account\'s was last while its '
        'server can\'t be asked', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      Future<ChatTextDirection> direction({bool away = false}) async {
        final container = open(adapter: away ? _Down() : null);
        container.listen(chatReadingDirectionProvider, (_, _) {});
        await pumpEventQueue();
        final now = container.read(chatReadingDirectionProvider);
        container.dispose();
        return now;
      }

      server.settings = {
        'ui': {'chatDirection': 'RTL'},
      };
      check(await direction()).equals(ChatTextDirection.rightToLeft);
      check(await direction(away: true)).equals(ChatTextDirection.rightToLeft);
      server.settings = {'ui': <String, dynamic>{}};
      check(await direction()).equals(ChatTextDirection.auto);
      check(await direction(away: true)).equals(ChatTextDirection.auto);
    });

    test('the reading direction is never the last account\'s, also where the '
        'next one\'s settings can\'t be read', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      server.settings = {
        'ui': {'chatDirection': 'RTL'},
      };
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      final next = ApiService(
        serverConfig: const ServerConfig(
          id: 'b',
          name: 'B',
          url: 'https://chat.example',
        ),
        workerManager: workers,
        authToken: 'token',
      )..dio.httpClientAdapter = (_Flaky(server, Future.value())..fails = true);
      final container = open(
        client: (ref, api) => ref.watch(_serverReads) == 0 ? api : next,
      );
      final seen = <ChatTextDirection>[];
      container.listen(
        chatReadingDirectionProvider,
        (_, now) => seen.add(now),
      );
      await pumpEventQueue();
      check(seen).deepEquals([ChatTextDirection.rightToLeft]);
      container.read(_serverReads.notifier).again();
      check(
        container.read(chatReadingDirectionProvider),
      ).equals(ChatTextDirection.auto);
      await pumpEventQueue();
      check(
        container.read(chatReadingDirectionProvider),
      ).equals(ChatTextDirection.auto);
      check(lastInterfaceSettings('b')).isNull();
      check(
        lastInterfaceSettings('a')?.chatDirection,
      ).equals(ChatTextDirection.rightToLeft);
    });

    test('reading finished answers is the account\'s in its chats, this '
        'device\'s in others, and off in both at first', () async {
      server.settings = {
        'ui': {'theme': 'dark'},
      };
      final accounts = open();
      final device = open(model: rig);
      bool reads(ProviderContainer container) =>
          container.read(readFinishedAnswersProvider);
      for (final container in [accounts, device]) {
        container.listen(readFinishedAnswersProvider, (_, _) {});
      }
      await pumpEventQueue();
      check([reads(accounts), reads(device)]).deepEquals([false, false]);
      check(accounts.read(readFinishedAnswersSwitchProvider))
          .equals((on: false, account: true));

      await device
          .read(readFinishedAnswersProvider.notifier)
          .set(true, account: false);
      check([reads(accounts), reads(device)]).deepEquals([false, true]);
      check(server.settings['ui'] as Map).deepEquals({'theme': 'dark'});
      // It is there again after a start.
      check(open(model: rig).read(readFinishedAnswersProvider)).isTrue();

      await accounts
          .read(readFinishedAnswersProvider.notifier)
          .set(true, account: true);
      check(reads(accounts)).isTrue();
      check(server.settings['ui'] as Map)
          .deepEquals({'theme': 'dark', 'responseAutoPlayback': true});
    });

    test('is off as soon as one of its two reads fails', () async {
      final defaults = Completer<void>();
      final flaky = _Flaky(server, defaults.future);
      final container = open(adapter: flaky);
      await turnedOn(container);

      flaky.fails = true;
      readAccountSwitchesAnew(container.invalidate);
      await pumpEventQueue();
      check(on(container)).isFalse();
      defaults.complete();
    });

    test("a switch the account took isn't called failed when it can't be read "
        "back, and isn't waited for until it can", () {
      onFakeTime(() async {
        final offline = _OfflineOnceSaved(server);
        final container = open(
          adapter: offline,
          retry: retryUnlessTailscaleRefused,
        );
        await turnedOn(container);
        bool? shown() => container.read(dictationAutoSendSwitchProvider).on;

        final began = clock.now();
        await set(container, false, account: true);
        check(clock.now().difference(began)).equals(Duration.zero);
        check(server.settings['ui'] as Map)
            .deepEquals({'speechAutoSend': false, 'theme': 'dark'});
        check(shown()).isNull();
        check(on(container)).isFalse();

        // The app reads it again by itself.
        offline.ended = true;
        await Future<void>.delayed(const Duration(seconds: 1));
        check(shown()).equals(false);
      });
    });

    test('a switch that could not be stored on the device stays as it was, '
        'also when the settings are read again', () async {
      final store = _Full();
      PreferencesStore.debugOverride(store);
      final container = open(model: rig);
      await set(container, true, account: false);
      store.full = true;

      await check(set(container, false, account: false)).throws<StateError>();
      check(on(container)).isTrue();
      container.invalidate(appSettingsProvider);
      await pumpEventQueue();
      check(on(container)).isTrue();
    });

    test('a tap sets the switch that was shown, or none', () async {
      final accounts = open();
      await turnedOn(accounts);
      await set(accounts, false, account: false);
      check(server.settings['ui'] as Map)
          .deepEquals({'speechAutoSend': true, 'theme': 'dark'});
      check(on(accounts)).isTrue();

      final device = open(model: rig);
      final asked = server.log.length;
      await set(device, true, account: true);
      check(server.log).length.equals(asked);
      check(here(device)).isFalse();
    });

    test('stays off when the account\'s cannot be read', () async {
      final container = open(adapter: _Down());
      await container
          .read(appSettingsProvider.notifier)
          .setVoiceAutoSendFinal(true);
      await check(container.read(rawUserSettingsProvider.future)).throws();
      await pumpEventQueue();
      check(on(container)).isFalse();
    });

    test(
      'is not taken from this device while the account is not signed in yet',
      () async {
        signedIn = false;
        for (final model in [account, null]) {
          final container = open(model: model);
          await container
              .read(appSettingsProvider.notifier)
              .setVoiceAutoSendFinal(true);
          check(on(container)).isFalse();
          await pumpEventQueue();
          check(on(container)).isFalse();
          check(container.read(dictationAutoSendSwitchProvider))
              .equals((on: null, account: true));
          await check(set(container, false, account: true))
              .throws<StateError>();
          check(here(container)).isTrue();
        }
      },
    );

    test("is the account's in a chat with a connection of its server, and "
        'with no model chosen', () async {
      for (final model in [direct(DirectModelSource.openWebUi), null]) {
        await turnedOn(open(model: model));
      }
    });

    test('words are spoken for a model of one service, in one conversation, '
        'however often the server list is read', () async {
      final container = open(model: rig);
      await container.read(activeServerProvider.future);
      final target = dictationTarget(container.read);
      check(
            dictationTarget(
              open(
                model: Model(id: rig.id, name: 'Reef'),
              ).read,
            ),
          )
          .has((it) => (it.modelId, it.service), 'model')
          .not((it) => it.equals((target.modelId, target.service)));

      container.read(_serverReads.notifier).again();
      check(dictationTarget(container.read)).equals(target);
      await container.read(activeServerProvider.future);
      check(dictationTarget(container.read)).equals(target);
      container.read(chatPicksSessionProvider.notifier).newConversation();
      check(dictationTarget(container.read)).not((it) => it.equals(target));
    });

    // The selected model can still be the last chat's.
    Conversation opened(String? model, ChatStorageKind storage) =>
        annotateConversationStorage(
          Conversation(
            id: 'c1',
            title: 'Tides',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: model,
          ),
          storage,
        );
    final accountRig = direct(DirectModelSource.openWebUi);
    final accountChat = opened('heron', ChatStorageKind.openWebUi);
    final rigChat = opened(rig.id, ChatStorageKind.directLocal);
    for (final (what, chat, selected, listed, picked, accounts) in [
      (
        "the account's, the last chat's model still selected",
        accountChat,
        rig,
        [account],
        false,
        true,
      ),
      (
        "the account's, its models still loading",
        accountChat,
        rig,
        null,
        false,
        true,
      ),
      (
        "the account's, with a model of this device picked in it",
        accountChat,
        rig,
        [account],
        true,
        false,
      ),
      (
        "a connection's of this device, the last chat's model still selected",
        rigChat,
        account,
        [rig],
        false,
        false,
      ),
      (
        "a connection's of this device, its models still loading",
        rigChat,
        account,
        null,
        false,
        false,
      ),
      (
        "a connection's of this device, with a model of the account's picked "
            'in it',
        rigChat,
        account,
        [account],
        true,
        true,
      ),
      (
        "a connection's of this device, with a model of the account's picked "
            'in it and still looked for',
        rigChat,
        account,
        null,
        true,
        true,
      ),
      (
        "a connection's of this device, its model gone",
        opened(null, ChatStorageKind.directLocal),
        null,
        <Model>[],
        false,
        false,
      ),
      (
        "with a connection of the account's",
        opened(accountRig.id, ChatStorageKind.openWebUi),
        accountRig,
        [accountRig],
        false,
        true,
      ),
    ]) {
      test('is ${accounts ? "the account's" : "this device's"} in an open chat '
          'that is $what', () async {
        final container = open(model: selected, chat: chat, listed: listed);
        if (picked) {
          container.read(isManualModelSelectionProvider.notifier).set(true);
        }
        if (accounts) return turnedOn(container);
        await pumpEventQueue();
        check(on(container)).isFalse();
        final asked = server.log.length;
        await set(container, true, account: false);
        await pumpEventQueue();
        check(on(container)).isTrue();
        check(server.log).length.equals(asked);
      });
    }

    test('words are spoken for the model that the send would use', () async {
      const other = Model(id: 'egret', name: 'Egret');
      final container = open(
        model: account,
        chat: accountChat,
        listed: [other],
        fallback: other,
      );
      await container.read(modelsProvider.future);
      await container.read(defaultModelProvider.future);
      // The account is asked whether it only hides the chat's own model.
      await pumpEventQueue();
      final target = dictationTarget(container.read);
      check(target.modelId).not((it) => it.equals(account.id));
    });

    test('words are spoken for no model while the picked one is still looked '
        'for', () async {
      final container = open(
        model: account,
        chat: opened('egret', ChatStorageKind.openWebUi),
      );
      container.read(isManualModelSelectionProvider.notifier).set(true);
      await pumpEventQueue();
      check(dictationTarget(container.read).modelId).isNull();
      // Whose switch counts, the pick says already.
      check(container.read(dictationAutoSendSwitchProvider).account).isTrue();
    });

    for (final (what, model, configured, primary) in [
      (
        'its own connection in the chat, beside an account',
        direct(DirectModelSource.device),
        true,
        PrimaryAccountKind.openWebUi,
      ),
      (
        'a Hermes chat beside an account',
        hermesSyntheticModel(),
        true,
        PrimaryAccountKind.openWebUi,
      ),
      ('no account', null, false, PrimaryAccountKind.openWebUi),
      ('LibreChat', null, true, PrimaryAccountKind.libreChat),
    ]) {
      test("is this device's with $what", () async {
        kind = primary;
        final container = open(model: model, configured: configured);
        await pumpEventQueue();
        check(on(container)).isFalse();
        await set(container, true, account: false);
        await pumpEventQueue();
        check(on(container)).isTrue();
        check(here(container)).isTrue();
        check(server.log).isEmpty();
      });
    }
  });
}

final class _Models extends Models {
  _Models(this.listed);

  final List<Model>? listed;

  @override
  Future<List<Model>> build() async =>
      listed ?? await Completer<Never>().future;
}

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this.listed);

  final List<Model>? listed;

  @override
  Future<DirectModelDiscoveryState> build() async => listed == null
      ? await Completer<Never>().future
      : DirectModelDiscoveryState(
          models: listed!.where(hasReservedDirectIdentity),
        );
}

/// [server], whose account settings fail once [fails], while its other answers
/// wait for [others].
final class _Flaky implements HttpClientAdapter {
  _Flaky(this.server, this.others);

  final HttpClientAdapter server;
  final Future<void> others;
  bool fails = false;

  @override
  Future<ResponseBody> fetch(options, stream, cancel) async {
    if (fails) {
      if (options.path.contains('user/settings')) {
        throw const SocketException('down');
      }
      await others;
    }
    return server.fetch(options, stream, cancel);
  }

  @override
  void close({bool force = false}) {}
}

/// [server], which can't be reached once it has saved something, until that has
/// [ended].
final class _OfflineOnceSaved implements HttpClientAdapter {
  _OfflineOnceSaved(this.server);

  final HttpClientAdapter server;
  bool _saved = false;
  bool ended = false;

  @override
  Future<ResponseBody> fetch(options, stream, cancel) async {
    if (_saved && !ended) throw const SocketException('offline');
    if (options.method == 'POST') _saved = true;
    return server.fetch(options, stream, cancel);
  }

  @override
  void close({bool force = false}) {}
}

/// A device whose storage takes nothing more once it is [full], while what was
/// written is read back until the app is closed, as SharedPreferences has it.
final class _Full extends InMemoryKeyValueStore {
  bool full = false;

  @override
  Future<bool> setBool(String key, bool value) async =>
      await super.setBool(key, value) && !full;
}

final class _Down implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(_, _, _) async =>
      throw const SocketException('down');

  @override
  void close({bool force = false}) {}
}
