import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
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
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'harbour',
  name: 'Harbour',
  url: 'https://harbour.example.test',
);

/// The device holds no list of the server's models.
final class _Storage implements OptimizedStorageService {
  @override
  Future<List<Model>> getLocalModels() async => const [];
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
enum _List { refused, notAList, empty, one }

final class _Server implements HttpClientAdapter {
  _Server(this.list);

  _List list;

  /// While set, the models are not answered until it completes.
  Completer<void>? held;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path != '/api/models') return _answer('{}', status: 404);
    await held?.future;
    return switch (list) {
      _List.refused => _answer('{}', status: 403),
      _List.notAList => _answer('<html>Sign in</html>'),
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
}

final class _Hermes extends HermesConfigController {
  _Hermes(this.config);
  final HermesConfig config;
  @override
  HermesConfig build() => config;

  void turnOff() => state = const HermesConfig();
}

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this.models);
  final List<Model> models;
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: models);
  @override
  Future<void> refresh() async {}

  void lose(List<Model> left) =>
      state = AsyncData(DirectModelDiscoveryState(models: left));
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
  void choose(String id) => state = state.copyWith(defaultModel: id);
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
  Future<ProviderContainer> app(
    _List list, {
    bool signedIn = true,
    bool client = true,
    PreferredBackend preferred = PreferredBackend.owui,
    HermesConfig hermesConfig = const HermesConfig(),
    List<Model>? directModels,
  }) async {
    server = _Server(list);
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(() => _Preferred(preferred)),
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(
          signedIn ? AuthStatus.authenticated : AuthStatus.unauthenticated,
        ),
        authTokenProvider3.overrideWithValue(signedIn ? 'token' : null),
        activeServerProvider.overrideWith(
          (ref) async => signedIn ? _server : null,
        ),
        apiServiceProvider.overrideWithValue(signedIn && client ? api : null),
        appSettingsProvider.overrideWith(_Settings.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        hermesConfigProvider.overrideWith(() => _Hermes(hermesConfig)),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(
          () => _Discovery(directModels ?? [reef]),
        ),
      ],
    );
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

  test('once the list can be read after all, the default is taken', () async {
    final c = await app(_List.refused);
    check(await modelForUnpickedSend(c.read)).isNull();
    server.list = _List.one;
    await c.read(modelsProvider.notifier).refresh();
    check((await modelForUnpickedSend(c.read))?.id).equals('tide');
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
