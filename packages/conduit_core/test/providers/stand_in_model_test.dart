import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show captureChatSendOwner, openHermesChat, startNewChat;
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/account_change_reset.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/voice/voice_session.dart' show VoiceCallRefusal;
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _server = ServerConfig(
  id: 'harbour',
  name: 'Harbour',
  url: 'https://harbour.example.test',
);

/// What the device holds of the server's models: nothing, if not said.
final class _Storage implements OptimizedStorageService {
  _Storage(this.kept);
  final List<Model> kept;

  @override
  Future<List<Model>> getLocalModels() async => kept;
  @override
  Future<void> saveLocalModels(List<Model> models) async {}
  @override
  Future<Model?> getLocalDefaultModel() async => null;
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// What the server answers when it is asked for its models.
enum _List { refused, notAList, unreadable, hidden, empty, one }

final class _Server implements HttpClientAdapter {
  _Server(this.list);

  _List list;

  /// How often the models were asked for.
  int asked = 0;

  /// While set, the models are not answered until it completes.
  Completer<void>? held;

  /// The same for the server's default model.
  Completer<void>? heldDefault;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path != '/api/models') {
      await heldDefault?.future;
      return _answer('{}', status: 404);
    }
    asked++;
    await held?.future;
    return switch (list) {
      _List.refused => _answer('{}', status: 403),
      _List.notAList => _answer('<html>Sign in</html>'),
      _List.unreadable => _answer(
        jsonEncode({
          'data': [<String, Object>{}],
        }),
      ),
      _List.hidden => _answer(
        jsonEncode({
          'data': [
            {
              'id': 'cellar',
              'name': 'Cellar',
              'info': {
                'meta': {'hidden': true},
              },
            },
          ],
        }),
      ),
      _List.empty => _answer(jsonEncode({'data': <Object>[]})),
      _List.one => _answer(
        jsonEncode({
          'data': [
            {'id': 'tide', 'name': 'Tide'},
          ],
        }),
      ),
    };
  }

  ResponseBody _answer(String body, {int status = 200}) =>
      ResponseBody.fromString(
        body,
        status,
        headers: {
          Headers.contentTypeHeader: [
            body.startsWith('<') ? 'text/html' : 'application/json',
          ],
        },
      );

  @override
  void close({bool force = false}) {}
}

final class _Preferred extends PreferredBackendController {
  _Preferred(this.preferred);
  final PreferredBackend preferred;
  @override
  PreferredBackend build() => preferred;
  void use(PreferredBackend backend) => state = backend;
}

final class _Hermes extends HermesConfigController {
  _Hermes(this.config);
  final HermesConfig config;
  @override
  HermesConfig build() => config;

  void turnOff() => state = const HermesConfig();
  void use(HermesConfig config) => state = config;
}

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this.models);
  final List<Model> models;
  @override
  Future<DirectModelDiscoveryState> build() async {
    await held?.future;
    return DirectModelDiscoveryState(models: models);
  }

  /// While set, the next read is not answered until it completes.
  Completer<void>? held;
  @override
  Future<void> refresh() async {}

  /// The profile [unread] could not be asked. [asking], others still are.
  void lose(List<Model> left, {String? unread, bool asking = false}) =>
      state = AsyncData(
        DirectModelDiscoveryState(
          models: left,
          errorsByProfile: {?unread: 'unreachable'},
          isRefreshing: asking,
        ),
      );

  /// Read anew, as after a connection was turned on.
  void readAnew(Completer<void> until) {
    held = until;
    ref.invalidateSelf();
  }
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
  void choose(String id) => state = state.copyWith(defaultModel: id);
}

/// The token of the account signed in, null for none.
final class _Session extends Notifier<String?> {
  _Session(this.token);
  final String? token;
  @override
  String? build() => token;
  void use(String? token) => state = token;
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  final registry = DirectModelRegistry();
  List<Model> offers(String profile, List<DirectRemoteModel> models) =>
      registry.replaceProfileModels(
        DirectConnectionProfile(
          id: profile,
          name: 'Rig',
          adapterKey: kOpenAiCompatibleAdapterKey,
          baseUrl: 'https://$profile.example.test/v1',
        ),
        models,
      );
  Model direct(String profile) =>
      offers(profile, [DirectRemoteModel(id: 'reef', name: 'Reef')]).single;
  late Model reef;
  late Model cove;
  const hermes = HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test/v1',
    apiKey: 'key',
  );

  late _Server server;
  late void Function(String? token) signInAs;
  Future<ProviderContainer> app(
    _List list, {
    bool signedIn = true,
    bool client = true,
    PreferredBackend preferred = PreferredBackend.owui,
    HermesConfig hermesConfig = const HermesConfig(),
    List<Model>? directModels,
    List<Model> kept = const [],
    List<Override> more = const [],
  }) async {
    server = _Server(list);
    final session = NotifierProvider<_Session, String?>(
      () => _Session(signedIn ? 'token' : null),
    );
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(() => _Preferred(preferred)),
        isAuthenticatedProvider2.overrideWith(
          (ref) => ref.watch(session) != null,
        ),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWith(
          (ref) => ref.watch(session) != null
              ? AuthStatus.authenticated
              : AuthStatus.unauthenticated,
        ),
        authTokenProvider3.overrideWith((ref) => ref.watch(session)),
        activeServerProvider.overrideWith(
          (ref) async => ref.watch(session) != null ? _server : null,
        ),
        apiServiceProvider.overrideWith((ref) {
          if (ref.watch(session) == null || !client) return null;
          final api = ApiService(
            serverConfig: _server,
            workerManager: WorkerManager(),
          );
          api.dio.httpClientAdapter = server;
          api.dio.interceptors.clear();
          return api;
        }),
        appSettingsProvider.overrideWith(_Settings.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage(kept)),
        hermesConfigProvider.overrideWith(() => _Hermes(hermesConfig)),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(
          () => _Discovery(directModels ?? [reef]),
        ),
        ...more,
      ],
    );
    signInAs = (token) => container.read(session.notifier).use(token);
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    await container.read(directModelDiscoveryProvider.future);
    // As the app keeps them.
    container.listen(modelsProvider, (_, _) {}, onError: (_, _) {});
    container.listen(selectedModelProvider, (_, _) {});
    return container;
  }

  setUp(() {
    reef = direct('rig');
    cove = direct('boat');
  });

  for (final (what, list, signedIn, client, preferred, config, takes) in [
    (
      'an account whose models were refused',
      _List.refused,
      true,
      true,
      PreferredBackend.owui,
      const HermesConfig(),
      null,
    ),
    (
      'an account whose models were answered by a sign-in page',
      _List.notAList,
      true,
      true,
      PreferredBackend.owui,
      const HermesConfig(),
      null,
    ),
    (
      "an account whose models can't be read one by one",
      _List.unreadable,
      true,
      true,
      PreferredBackend.owui,
      const HermesConfig(),
      null,
    ),
    (
      'an account whose models are all hidden',
      _List.hidden,
      true,
      true,
      PreferredBackend.owui,
      const HermesConfig(),
      null,
    ),
    (
      'an account with no client yet',
      _List.empty,
      true,
      false,
      PreferredBackend.owui,
      hermes,
      null,
    ),
    (
      'an account whose server has no models',
      _List.empty,
      true,
      true,
      PreferredBackend.owui,
      const HermesConfig(),
      'reef',
    ),
    (
      'an account whose server has one',
      _List.one,
      true,
      true,
      PreferredBackend.owui,
      const HermesConfig(),
      'tide',
    ),
    (
      'an account, with Direct connections preferred',
      _List.refused,
      true,
      true,
      PreferredBackend.direct,
      const HermesConfig(),
      'reef',
    ),
    (
      'no account',
      _List.refused,
      false,
      true,
      PreferredBackend.unset,
      const HermesConfig(),
      'reef',
    ),
    (
      'no account, with a Hermes that is off preferred',
      _List.refused,
      false,
      true,
      PreferredBackend.hermes,
      const HermesConfig(),
      null,
    ),
  ]) {
    test(
      'a send with $what takes ${takes ?? 'none'}, and the header shows it',
      () async {
        final c = await app(
          list,
          signedIn: signedIn,
          client: client,
          preferred: preferred,
          hermesConfig: config,
        );
        final expected = takes == 'reef' ? reef.id : takes;
        final sent = await modelForUnpickedSend(c.read);
        check(sent?.id).equals(expected);
        check(c.read(selectedModelProvider)?.id).equals(expected);
      },
    );
  }

  test('a send waits for the list still being read', () async {
    final c = await app(_List.empty);
    final held = server.held = Completer<void>();
    var done = false;
    final sent = modelForUnpickedSend(c.read).whenComplete(() => done = true);
    await pumpEventQueue();
    check(done).isFalse();
    held.complete();
    check((await sent)?.id).equals(reef.id);
  });

  for (final reading in ['for the first time', 'again', 'for a new account']) {
    test('a send does not wait without end for the default of a server whose '
        'models are read $reading, and the header shows it once it comes', () {
      onFakeTime(() async {
        final c = await app(_List.one);
        c.listen(defaultModelProvider, (_, _) {});
        if (reading != 'for the first time') {
          await c.read(modelsProvider.future);
          await c.read(defaultModelProvider.future);
        }
        final held = server.heldDefault = Completer<void>();
        final list = server.held = Completer<void>();
        if (reading == 'for a new account') signInAs('other-token');
        if (reading != 'for the first time') {
          resetOpenWebUiAccountState(c);
          await Future<void>.delayed(const Duration(milliseconds: 1));
          check(c.read(selectedModelProvider)).isNull();
          check(c.read(modelsProvider).hasValue).equals(reading == 'again');
        }
        ModelForSend? found;
        unawaited(
          takeModelForSend(
            c,
            captureChatSendOwner(c),
            stillSends: () => true,
          ).then((model) => found = model),
        );
        if (reading != 'again') {
          // That has limits of its own: waiting for it is not counted.
          await Future<void>.delayed(const Duration(seconds: 20));
          list.complete();
        }
        await Future<void>.delayed(const Duration(seconds: 4));
        check(found).isNull();
        await Future<void>.delayed(const Duration(seconds: 2));
        check(found).equals(ModelForSend.none);
        if (!list.isCompleted) list.complete();
        held.complete();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(c.read(selectedModelProvider)?.id).equals('tide');
      });
    });
  }

  test('once the list can be read after all, the default is taken', () async {
    final c = await app(_List.refused);
    check(await modelForUnpickedSend(c.read)).isNull();
    server.list = _List.one;
    await c.read(modelsProvider.notifier).refresh();
    check((await modelForUnpickedSend(c.read))?.id).equals('tide');
  });

  test('each send after a list that could not be read asks for it once more, '
      'waits for that answer and goes by it', () async {
    final c = await app(_List.refused, directModels: const []);
    Future<ModelForSend> send() =>
        takeModelForSend(c, captureChatSendOwner(c), stillSends: () => true);
    for (var tries = 0; tries < 2; tries++) {
      check(await send()).equals(ModelForSend.unread);
      await pumpEventQueue();
    }
    final asked = server.asked;
    server.list = _List.one;
    check(await send()).equals(ModelForSend.taken);
    check(c.read(selectedModelProvider)?.id).equals('tide');
    check(server.asked).equals(asked + 1);
  });

  test('a new call, too, goes by the read its own try begins', () async {
    final c = await app(
      _List.refused,
      more: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        userPermissionsProvider.overrideWith((ref) async => const {}),
      ],
    );
    c.read(hermesSecretsLoadingProvider.notifier).set(false);
    final call = Provider(
      (ref) =>
          () => resolveVoiceCallEligibility(ref, newChat: true),
    );
    for (var tries = 0; tries < 2; tries++) {
      check((await c.read(call)()).refusal)
          .equals(VoiceCallRefusal.modelsUnread);
      await pumpEventQueue();
    }
    server.list = _List.one;
    check((await c.read(call)()).model?.id).equals('tide');
  });

  test('while the list is unread and another service or the device offers one, '
      'a send asks to choose', () {
    onFakeTime(() async {
      for (final kept in const [
        <Model>[],
        [Model(id: 'ebb', name: 'Ebb')],
      ]) {
        final c = await app(
          kept.isEmpty ? _List.refused : _List.one,
          directModels: kept.isEmpty ? null : const [],
          kept: kept,
        );
        c.listen(defaultModelProvider, (_, _) {});
        final list = server.held = Completer<void>();
        final standard = server.heldDefault = Completer<void>();
        ModelForSend? found;
        unawaited(
          takeModelForSend(
            c,
            captureChatSendOwner(c),
            stillSends: () => true,
          ).then((model) => found = model),
        );
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (kept.isEmpty) list.complete();
        await Future<void>.delayed(const Duration(seconds: 6));
        check(found).equals(ModelForSend.none);
        if (!list.isCompleted) list.complete();
        standard.complete();
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    });
  });

  test('a send waits five seconds for a list asked for once more', () {
    onFakeTime(() async {
      final c = await app(_List.refused);
      check(await modelForUnpickedSend(c.read)).isNull();
      server.held = Completer<void>();
      var done = false;
      unawaited(modelForUnpickedSend(c.read).then((_) => done = true));
      await Future<void>.delayed(const Duration(seconds: 4));
      check(done).isFalse();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      check(done).isTrue();
    });
  });

  test('an open Hermes chat goes on with its own service', () async {
    final c = await app(_List.refused, hermesConfig: hermes);
    c
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tide',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          ),
        );
    c.read(selectedModelProvider.notifier).clear();
    check(await modelForUnpickedSend(c.read))
        .isNotNull()
        .has(isHermesModel, 'is Hermes')
        .isTrue();
  });

  test('an open Hermes chat goes on with it before Hermes is ready', () async {
    final c = await app(_List.refused);
    c
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tide',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          ),
        );
    check(await modelForUnpickedSend(c.read))
        .isNotNull()
        .has(isHermesModel, 'is Hermes')
        .isTrue();
  });

  test('a default of the server that is a Direct model reached through it '
      'stays when the list is read again', () async {
    final relayed = registry
        .replaceProfileModels(
          DirectConnectionProfile(
            id: 'relay',
            name: 'Relay',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://relay.example.test/v1',
          ),
          [DirectRemoteModel(id: 'reef', name: 'Reef')],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: 0,
        )
        .single;
    final wireId = directBindingOf(relayed)!.openWebUiModelId!;
    for (final inSettings in [true, false]) {
      final c = await app(_List.one, directModels: [relayed]);
      c.listen(defaultModelProvider, (_, _) {});
      await c.read(defaultModelProvider.future);
      if (inSettings) {
        (c.read(appSettingsProvider.notifier) as _Settings).choose(wireId);
      } else {
        c.read(selectedModelProvider.notifier).set(relayed);
      }
      await c.read(defaultModelProvider.future);
      await pumpEventQueue();
      if (inSettings) {
        check(c.read(selectedModelProvider)?.id).equals(relayed.id);
      }
      final shown = <String?>[];
      c.listen(selectedModelProvider, (_, model) => shown.add(model?.id));
      server.heldDefault = Completer<void>();
      await c.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      check(
        because: 'in Settings: $inSettings',
        shown,
      ).not((it) => it.contains(null));
      server.heldDefault!.complete();
    }
  });

  test('New Chat after a chat on the second Direct connection shows the '
      'default, the first, when the server has no models', () async {
    final c = await app(_List.empty, directModels: [reef, cove]);
    c.listen(defaultModelProvider, (_, _) {});
    await c.read(defaultModelProvider.future);
    c.read(selectedModelProvider.notifier).set(cove);
    c.read(isManualModelSelectionProvider.notifier).set(true);
    final held = server.heldDefault = Completer<void>();
    startNewChat(c);
    await pumpEventQueue();
    check(c.read(selectedModelProvider)?.id).equals(reef.id);
    held.complete();
    check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
  });

  test('New Chat after a chat on a Direct model does not keep it while the '
      'default is looked up', () async {
    for (final list in [_List.refused, _List.one]) {
      final c = await app(list);
      c.listen(defaultModelProvider, (_, _) {});
      await c.read(defaultModelProvider.future);
      // Picked by hand, in the chat that is open.
      c.read(selectedModelProvider.notifier).set(reef);
      c.read(isManualModelSelectionProvider.notifier).set(true);
      final held = server.heldDefault = Completer<void>();

      startNewChat(c);
      await pumpEventQueue();
      final usual = list == _List.one ? 'tide' : null;
      check(c.read(selectedModelProvider)?.id).equals(usual);
      final sent = modelForUnpickedSend(c.read);
      held.complete();
      check((await sent)?.id).equals(usual);
    }
  });

  test('a Default Model in Settings of another service is used while the '
      'account has no client yet', () async {
    final c = await app(_List.empty, client: false);
    (c.read(appSettingsProvider.notifier) as _Settings).choose(reef.id);
    check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
    check(c.read(selectedModelProvider)?.id).equals(reef.id);
    // Asked for again, it stays.
    c.invalidate(defaultModelProvider);
    check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
    check(c.read(selectedModelProvider)?.id).equals(reef.id);
  });

  test('a refusal takes back that the server has none', () async {
    final c = await app(_List.empty);
    c.listen(defaultModelProvider, (_, _) {});
    check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
    for (final list in [_List.refused, _List.notAList]) {
      server.list = list;
      await c.read(modelsProvider.notifier).refresh();
      check(await modelForUnpickedSend(c.read)).isNull();
      check(c.read(selectedModelProvider)).isNull();
      server.list = _List.empty;
      await c.read(modelsProvider.notifier).refresh();
      check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
    }
  });

  test("a default that can't be worked out is none", () async {
    final c = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        preferredBackendProvider.overrideWith(
          () => _Preferred(PreferredBackend.owui),
        ),
        defaultModelProvider.overrideWith(
          (ref) async => throw StateError('unreadable'),
        ),
      ],
    );
    addTearDown(c.dispose);
    check(await modelForUnpickedSend(c.read)).isNull();
  });

  test('a Default Model in Settings that is not listed brings no other '
      'service in', () async {
    final c = await app(_List.refused);
    c.listen(defaultModelSettingSelectionProvider, (_, _) {});
    await c.read(modelsProvider.future);
    (c.read(appSettingsProvider.notifier) as _Settings).choose('gone');
    await pumpEventQueue();
    check(c.read(selectedModelProvider)).isNull();

    // One that is listed is used.
    (c.read(appSettingsProvider.notifier) as _Settings).choose(reef.id);
    await pumpEventQueue();
    check(c.read(selectedModelProvider)?.id).equals(reef.id);
  });

  const gateway = HermesConfig(
    enabled: true,
    mode: HermesBackendMode.desktopGateway,
    baseUrl: 'https://hermes.example.test',
    desktopProfile: 'default',
  );
  final harbourAgent = hermesDesktopModel(
    modelId: 'harbour-large',
    name: 'Harbour Large',
    provider: 'harbour',
  );

  group('without an account, the Default Model set in Settings counts '
      'whatever was chosen at setup', () {
    Future<ProviderContainer> phone(
      PreferredBackend setup,
      String chosen, {
      HermesConfig hermesConfig = gateway,
      List<Model>? directModels,
      List<Model> Function()? gatewayModels,
      List<Override> more = const [],
    }) async {
      final c = await app(
        _List.refused,
        signedIn: false,
        preferred: setup,
        hermesConfig: hermesConfig,
        directModels: directModels ?? [reef, cove],
        more: [
          hermesDesktopModelsProvider.overrideWith((ref) async {
            ref.watch(hermesApiServiceProvider);
            return gatewayModels?.call() ?? const [];
          }),
          ...more,
        ],
      );
      c.listen(defaultModelSettingSelectionProvider, (_, _) {});
      (c.read(appSettingsProvider.notifier) as _Settings).choose(chosen);
      await c.read(modelsProvider.future);
      await pumpEventQueue();
      return c;
    }

    for (final (setup, default_) in [
      (PreferredBackend.direct, 'the Hermes agent'),
      (PreferredBackend.direct, "a model of Hermes's gateway"),
      (PreferredBackend.direct, 'the second Direct model'),
      (PreferredBackend.hermes, 'the Hermes agent'),
      (PreferredBackend.hermes, "a model of Hermes's gateway"),
      (PreferredBackend.hermes, 'the second Direct model'),
      (PreferredBackend.unset, 'the Hermes agent'),
      (PreferredBackend.unset, 'the second Direct model'),
      (PreferredBackend.libreChat, 'the Hermes agent'),
      (PreferredBackend.libreChat, 'the second Direct model'),
    ]) {
      test('$default_, with ${setup.name} chosen there', () async {
        final chosen = switch (default_) {
          'the Hermes agent' => kHermesDefaultModelId,
          'the second Direct model' => cove.id,
          _ => harbourAgent.id,
        };
        final c = await phone(
          setup,
          chosen,
          gatewayModels: () => [harbourAgent],
        );
        // The chat before was on another service's model, picked by hand.
        c
            .read(selectedModelProvider.notifier)
            .set(chosen == cove.id ? hermesSyntheticModel() : reef);
        c.read(isManualModelSelectionProvider.notifier).set(true);

        startNewChat(c);
        check(
          because: 'at once',
          c.read(selectedModelProvider)?.id,
        ).equals(chosen);
        await pumpEventQueue();
        check((await c.read(defaultModelProvider.future))?.id).equals(chosen);
        check((await modelForUnpickedSend(c.read))?.id).equals(chosen);
        check(c.read(selectedModelProvider)?.id).equals(chosen);

        // The models are read again.
        await c.read(modelsProvider.notifier).refresh();
        await pumpEventQueue();
        check(c.read(selectedModelProvider)?.id).equals(chosen);
      });
    }

    test('at the next start, too', () async {
      final c = await phone(PreferredBackend.direct, kHermesDefaultModelId);
      c.invalidate(selectedModelProvider);
      check(c.read(selectedModelProvider)?.id).equals(kHermesDefaultModelId);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id).equals(kHermesDefaultModelId);
    });

    test('for a call, too', () async {
      for (final (setup, chosen) in [
        (PreferredBackend.direct, kHermesDefaultModelId),
        (PreferredBackend.hermes, cove.id),
      ]) {
        final c = await phone(setup, chosen);
        c.read(hermesSecretsLoadingProvider.notifier).set(false);
        c.read(selectedModelProvider.notifier).clear();
        final call = Provider(
          (ref) =>
              () => resolveVoiceCallEligibility(ref, newChat: true),
        );
        check((await c.read(call)()).model?.id).equals(chosen);
      }
    });

    test('but not once its connection is off: setup decides again', () async {
      final c = await phone(PreferredBackend.direct, kHermesDefaultModelId);
      (c.read(hermesConfigProvider.notifier) as _Hermes).turnOff();
      await pumpEventQueue();
      startNewChat(c);
      await pumpEventQueue();
      check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);

      final d = await phone(PreferredBackend.hermes, cove.id);
      (d.read(directModelDiscoveryProvider.notifier) as _Discovery).lose([
        reef,
      ]);
      await pumpEventQueue();
      startNewChat(d);
      await pumpEventQueue();
      check((await modelForUnpickedSend(d.read))?.id)
          .equals(kHermesDefaultModelId);
    });

    test('nor once its gateway no longer offers it', () async {
      for (final (setup, takes) in [
        (PreferredBackend.direct, reef.id),
        (PreferredBackend.hermes, kHermesDefaultModelId),
      ]) {
        final c = await phone(setup, harbourAgent.id);
        startNewChat(c);
        await pumpEventQueue();
        check((await modelForUnpickedSend(c.read))?.id).equals(takes);
      }
    });

    test("one of a gateway whose list can't be read brings no other model in, "
        'and is there once it can', () async {
      for (final setup in [PreferredBackend.direct, PreferredBackend.hermes]) {
        var away = true;
        final c = await phone(
          setup,
          harbourAgent.id,
          gatewayModels: () =>
              away ? throw StateError('unreachable') : [harbourAgent],
        );
        startNewChat(c);
        await pumpEventQueue();
        check(because: setup.name, await modelForUnpickedSend(c.read)).isNull();
        check(because: setup.name, c.read(selectedModelProvider)).isNull();

        away = false;
        c.invalidate(hermesDesktopModelsProvider);
        await pumpEventQueue();
        check(
          because: setup.name,
          c.read(selectedModelProvider)?.id,
        ).equals(harbourAgent.id);

        // Read already, it stays while the gateway is away again.
        away = true;
        c.invalidate(hermesDesktopModelsProvider);
        await pumpEventQueue();
        startNewChat(c);
        await pumpEventQueue();
        check(
          because: setup.name,
          c.read(selectedModelProvider)?.id,
        ).equals(harbourAgent.id);
      }
    });

    test('one of a gateway does not count on a connection that offers none, '
        'and its agent does', () async {
      final c = await phone(
        PreferredBackend.direct,
        harbourAgent.id,
        hermesConfig: hermes,
      );
      startNewChat(c);
      await pumpEventQueue();
      check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);

      (c.read(appSettingsProvider.notifier) as _Settings).choose(
        kHermesDefaultModelId,
      );
      startNewChat(c);
      await pumpEventQueue();
      check((await modelForUnpickedSend(c.read))?.id)
          .equals(kHermesDefaultModelId);
    });

    test("another gateway whose list can't be read does not have the models of "
        'the one before', () async {
      var away = false;
      final c = await phone(
        PreferredBackend.direct,
        harbourAgent.id,
        gatewayModels: () =>
            away ? throw StateError('unreachable') : [harbourAgent],
      );
      startNewChat(c);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id).equals(harbourAgent.id);

      away = true;
      (c.read(hermesConfigProvider.notifier) as _Hermes).use(
        gateway.copyWith(baseUrl: 'https://other-hermes.example.test'),
      );
      await pumpEventQueue();
      startNewChat(c);
      await pumpEventQueue();
      check(await modelForUnpickedSend(c.read)).isNull();
      check(c.read(selectedModelProvider)).isNull();

      away = false;
      c.invalidate(hermesDesktopModelsProvider);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id).equals(harbourAgent.id);
    });

    final boatIsOn = effectiveDirectConnectionProfilesProvider
        .overrideWithValue(
          AsyncData([
            DirectConnectionProfile(
              id: 'boat',
              name: 'Rig',
              adapterKey: kOpenAiCompatibleAdapterKey,
              baseUrl: 'https://boat.example.test/v1',
            ),
          ]),
        );

    for (final (why, leave) in <(String, void Function(_Discovery))>[
      ("couldn't be read", (d) => d.lose([reef], unread: 'boat')),
      (
        'is not in the list kept on the device',
        (d) {
          d.lose([reef], asking: true);
        },
      ),
      (
        'was just turned on',
        (d) {
          d.lose([reef]);
          d.readAnew(Completer<void>());
        },
      ),
    ]) {
      test('a Direct one whose connection $why brings no other service in, '
          'and is there once it is read', () async {
        for (final setup in [
          PreferredBackend.direct,
          PreferredBackend.hermes,
        ]) {
          final c = await phone(setup, cove.id, more: [boatIsOn]);
          final discovery =
              c.read(directModelDiscoveryProvider.notifier) as _Discovery;
          leave(discovery);
          await pumpEventQueue();
          startNewChat(c);
          await pumpEventQueue();
          check(because: setup.name, c.read(selectedModelProvider)).isNull();

          discovery.lose([reef, cove]);
          await pumpEventQueue();
          check(
            because: setup.name,
            c.read(selectedModelProvider)?.id,
          ).equals(cove.id);

          // Read, and without it: gone.
          discovery.lose([reef]);
          await pumpEventQueue();
          startNewChat(c);
          await pumpEventQueue();
          check(because: setup.name, c.read(selectedModelProvider)?.id).equals(
            setup == PreferredBackend.direct ? reef.id : kHermesDefaultModelId,
          );
        }
      });
    }

    test(
      'a call does not take the one from before when another is set while it '
      'begins',
      () async {
        final c = await phone(
          PreferredBackend.direct,
          reef.id,
          directModels: [reef],
          more: [boatIsOn],
        );
        (c.read(directModelDiscoveryProvider.notifier) as _Discovery).lose([
          reef,
        ], unread: 'boat');
        await pumpEventQueue();
        c.read(hermesSecretsLoadingProvider.notifier).set(false);
        c.read(selectedModelProvider.notifier).clear();
        final given = <String?>[];
        c.listen(selectedModelProvider, (_, model) => given.add(model?.id));
        final call = Provider(
          (ref) =>
              () => resolveVoiceCallEligibility(ref, newChat: true),
        );
        final answer = c.read(call)();
        // It has read the default, and has not taken it yet.
        for (var turn = 0; turn < 50; turn++) {
          await Future<void>.value();
        }
        check(given).isEmpty();
        (c.read(appSettingsProvider.notifier) as _Settings).choose(cove.id);
        check((await answer).model).isNull();
        check(given).not((it) => it.contains(reef.id));
      },
    );

    test('Hermes whose key is still being read brings no other service in, '
        'and is there once it is', () async {
      final c = await phone(
        PreferredBackend.direct,
        kHermesDefaultModelId,
        hermesConfig: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.test/v1',
        ),
      );
      c.read(hermesSecretsLoadingProvider.notifier).set(true);
      startNewChat(c);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)).isNull();
      c.read(hermesSecretsLoadingProvider.notifier).set(false);
      (c.read(hermesConfigProvider.notifier) as _Hermes).use(hermes);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id).equals(kHermesDefaultModelId);
    });

    test('an open Hermes chat stays on its own service', () async {
      final c = await phone(PreferredBackend.hermes, cove.id);
      final chat = markNativeHermesConversation(
        Conversation(
          id: 'local:hermes_tide',
          title: 'Tides',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );
      openHermesChat(c.read, chat, hermesSyntheticModel());
      (c.read(directModelDiscoveryProvider.notifier) as _Discovery).lose([
        cove,
      ]);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id).equals(kHermesDefaultModelId);
    });
  });

  for (final (setup, takes) in [
    (PreferredBackend.owui, 'tide'),
    (PreferredBackend.hermes, kHermesDefaultModelId),
  ]) {
    test('with an account and ${setup.name} chosen there, a call goes on '
        "while the default's gateway can't be read", () async {
      final c = await app(
        _List.one,
        preferred: setup,
        hermesConfig: gateway,
        more: [
          hermesDesktopModelsProvider.overrideWith(
            (ref) async => throw StateError('unreachable'),
          ),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          userPermissionsProvider.overrideWith((ref) async => const {}),
        ],
      );
      (c.read(appSettingsProvider.notifier) as _Settings).choose(
        harbourAgent.id,
      );
      c.read(hermesSecretsLoadingProvider.notifier).set(false);
      c.read(selectedModelProvider.notifier).clear();
      final call = Provider(
        (ref) =>
            () => resolveVoiceCallEligibility(ref, newChat: true),
      );
      check((await c.read(call)()).model?.id).equals(takes);
    });
  }

  group('a model nobody picked goes with the account it was chosen for', () {
    /// What was chosen without an account, or with another, once the account
    /// 'next' is signed in, whose models [list] says.
    Future<ProviderContainer> signedInNext(
      _List list, {
      String? before,
      bool signsOut = false,
      void Function(ProviderContainer c)? choose,
    }) async {
      final c = await app(_List.one, signedIn: before != null);
      c.listen(defaultModelProvider, (_, _) {});
      await c.read(defaultModelProvider.future);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id)
          .equals(before == null ? reef.id : 'tide');
      choose?.call(c);
      server
        ..list = list
        ..held = Completer<void>();
      if (signsOut) {
        signInAs(null);
        c.read(selectedModelProvider);
        await Future<void>.value();
      }
      signInAs('next');
      await c.read(activeServerProvider.future);
      await pumpEventQueue();
      return c;
    }

    for (final (before, signsOut) in [
      (null, false),
      ('token', false),
      ('token', true),
    ]) {
      test('${before == null ? 'none' : 'another'} before'
          '${signsOut ? ', signed out in between' : ''}, and the next '
          "one's models are refused: none", () async {
        final c = await signedInNext(
          _List.refused,
          before: before,
          signsOut: signsOut,
        );
        // Already while they are read: a send waits for the answer.
        check(c.read(selectedModelProvider)).isNull();
        final sent = modelForUnpickedSend(c.read);
        server.held!.complete();
        check(await sent).isNull();
        await pumpEventQueue();
        check(c.read(selectedModelProvider)).isNull();
      });
    }

    test(
      'Hermes, preferred until the sign-in made Open WebUI so: none',
      () async {
        final c = await app(
          _List.refused,
          signedIn: false,
          preferred: PreferredBackend.hermes,
          hermesConfig: hermes,
        );
        c.listen(defaultModelProvider, (_, _) {});
        await c.read(defaultModelProvider.future);
        check(c.read(selectedModelProvider))
            .isNotNull()
            .has(isHermesModel, 'is Hermes')
            .isTrue();
        server.held = Completer<void>();
        signInAs('next');
        await c.read(activeServerProvider.future);
        await pumpEventQueue();
        (c.read(preferredBackendProvider.notifier) as _Preferred).use(
          PreferredBackend.owui,
        );
        await pumpEventQueue();
        check(c.read(selectedModelProvider)).isNull();
        server.held!.complete();
        check(await modelForUnpickedSend(c.read)).isNull();
      },
    );

    test('one that may stand in here too is chosen again', () async {
      final c = await signedInNext(_List.empty);
      server.held!.complete();
      check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
      check(c.read(selectedModelProvider)?.id).equals(reef.id);
    });

    test('the Default Model in Settings stays', () async {
      final c = await signedInNext(
        _List.refused,
        choose: (c) =>
            (c.read(appSettingsProvider.notifier) as _Settings).choose(reef.id),
      );
      server.held!.complete();
      check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
      check(c.read(selectedModelProvider)?.id).equals(reef.id);
    });

    test('one picked by hand stays', () async {
      final c = await signedInNext(
        _List.refused,
        choose: (c) =>
            c.read(isManualModelSelectionProvider.notifier).set(true),
      );
      server.held!.complete();
      await pumpEventQueue();
      check(c.read(selectedModelProvider)?.id).equals(reef.id);
    });

    test("signed out, the server's model goes", () async {
      final c = await app(_List.one);
      c.listen(defaultModelProvider, (_, _) {});
      await c.read(defaultModelProvider.future);
      check(c.read(selectedModelProvider)?.id).equals('tide');
      signInAs(null);
      await pumpEventQueue();
      check((await modelForUnpickedSend(c.read))?.id).equals(reef.id);
      check(c.read(selectedModelProvider)?.id).equals(reef.id);
    });
  });

  group('when the model in use is gone', () {
    test('an Open WebUI one leaves only another of its server', () {
      const missing = Model(id: 'gone', name: 'Gone');
      const other = Model(id: 'tide', name: 'Tide');
      for (final (listed, left) in [
        ([reef, hermesSyntheticModel()], null),
        ([reef, other], other),
      ]) {
        check(
          replacementForUnavailableLocalModel(
            models: listed,
            current: missing,
            automatic: listed.first,
          ),
        ).equals(left);
      }
    });

    Future<ProviderContainer> using(
      Model model,
      _List list, {
      bool signedIn = true,
    }) async {
      final c = await app(
        list,
        signedIn: signedIn,
        preferred: signedIn ? PreferredBackend.owui : PreferredBackend.unset,
        hermesConfig: hermes,
        directModels: [reef, cove],
      );
      await c.read(modelsProvider.future);
      await pumpEventQueue();
      c.read(selectedModelProvider.notifier).set(model);
      return c;
    }

    for (final (list, signedIn, left) in [
      (_List.refused, true, null),
      (_List.one, true, 'tide'),
      (_List.refused, false, 'cove'),
    ]) {
      test('a Direct connection leaves ${left ?? 'none'} '
          '${signedIn ? 'to an account' : 'without an account'}', () async {
        final c = await using(reef, list, signedIn: signedIn);
        offers('rig', const []);
        (c.read(directModelDiscoveryProvider.notifier) as _Discovery).lose([
          cove,
        ]);
        await c.read(modelsProvider.future);
        await pumpEventQueue();
        check(c.read(selectedModelProvider)?.id)
            .equals(left == 'cove' ? cove.id : left);
      });
    }

    test('Hermes leaves none to an account', () async {
      final c = await using(hermesSyntheticModel(), _List.refused);
      (c.read(hermesConfigProvider.notifier) as _Hermes).turnOff();
      await c.read(modelsProvider.future);
      await pumpEventQueue();
      check(c.read(selectedModelProvider)).isNull();
    });
  });
}
