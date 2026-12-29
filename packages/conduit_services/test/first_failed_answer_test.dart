@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

/// Every request fails: the server is starting again.
final class _Away implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{}',
    503,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _Hermes implements HermesBackendService {
  @override
  Future<List<Map<String, dynamic>>> listSkills() async => throw _away;

  @override
  Future<List<Map<String, dynamic>>> listToolsets() async => throw _away;

  @override
  Future<Map<String, dynamic>> getCapabilities() async => throw _away;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HermesOn extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(enabled: true);
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => _libreChat;
}

final class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'home';
}

final class _NoConnections extends PersonalConnectionsController {
  @override
  Future<PersonalConnectionsSnapshot?> build() async => throw _away;
}

final _away = DioException(
  requestOptions: RequestOptions(path: '/'),
  response: Response(
    requestOptions: RequestOptions(path: '/'),
    statusCode: 503,
  ),
);

final _libreChat = libreChatCatalog(
  startupConfig: const {},
  endpoints: const {
    'Loom': {'order': 0},
  },
  models: const {
    'Loom': ['heron'],
  },
);

/// What somebody waits for on the Mac while the server fails: said at the first
/// failure, not after the last of Riverpod's tries.
void main() {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'home',
      name: 'Home',
      url: 'https://openwebui.example.com',
    ),
    workerManager: WorkerManager(),
    authToken: 'token',
  )..dio.httpClientAdapter = _Away();
  final libreChat = LibreChatApiService(
    LibreChatHttpClient(
      server: LibreChatServer(baseUrl: 'https://librechat.example.com'),
      adapter: _Away(),
    ),
  );

  final openWebUi = <Override>[
    apiServiceProvider.overrideWithValue(api),
    activeServerProvider.overrideWith((ref) async => api.serverConfig),
    settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
    isAuthenticatedProvider2.overrideWithValue(true),
    authTokenProvider3.overrideWithValue('token'),
    openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
    currentUserProvider2.overrideWithValue(
      const User(
        id: 'me',
        username: 'robin',
        email: 'robin@example.com',
        role: 'user',
      ),
    ),
  ];
  final hermes = <Override>[
    hermesApiServiceProvider.overrideWithValue(_Hermes()),
    hermesConfigProvider.overrideWith(_HermesOn.new),
  ];

  final reads =
      <String, (List<Override>, Future<Object?> Function(ProviderContainer))>{
        'Hermes catalog': (hermes, (c) => HermesAdminService(c).catalog()),
        'Hermes Hidden Chats': (
          [
            ...hermes,
            hermesHiddenSessionsProvider.overrideWith(
              (ref) async => throw _away,
            ),
          ],
          (c) => HermesService(c).hidden(),
        ),
        "LibreChat's switches in the message box": (
          [
            modelsProvider.overrideWith(_Models.new),
            libreChatApiServiceProvider.overrideWithValue(libreChat),
            libreChatCapabilitiesProvider.overrideWith(
              (ref) async => throw _away,
            ),
          ],
          (c) => LibreChatService(
            c,
            events: EventBus(),
            accounts: AccountsService(c, events: EventBus()),
          ).composer(LibreChatComposerTarget(modelId: _libreChat.single.id)),
        ),
        "LibreChat's prompts": (
          [
            primaryAccountKindProvider.overrideWithValue(
              PrimaryAccountKind.libreChat,
            ),
            libreChatApiServiceProvider.overrideWithValue(libreChat),
            libreChatCapabilitiesProvider.overrideWith(
              (ref) async => throw _away,
            ),
          ],
          (c) => PromptsService(c).list(),
        ),
        'Integrations': (
          [
            ...openWebUi,
            personalConnectionsAccessProvider.overrideWithValue(
              const PersonalConnectionsAccess.allowed(),
            ),
            openWebUiAccountsProvider.overrideWith((ref) async => const []),
            personalConnectionsProvider.overrideWith(_NoConnections.new),
          ],
          (c) => IntegrationsService(c).list(),
        ),
        'Integrations, what the account may do known': (
          [
            ...openWebUi,
            userPermissionsProvider.overrideWith((ref) => const {}),
            personalConnectionsAccessProvider.overrideWithValue(
              const PersonalConnectionsAccess.allowed(),
            ),
            openWebUiAccountsProvider.overrideWith((ref) async => const []),
            personalConnectionsProvider.overrideWith(_NoConnections.new),
          ],
          (c) => IntegrationsService(c).list(),
        ),
        "a model's picture": (
          openWebUi,
          (c) => FilesService(c).modelImage('home', 'kestrel'),
        ),
        'valves': (
          [
            ...openWebUi,
            modelsProvider.overrideWith(_Models.new),
            userPermissionsProvider.overrideWith((ref) async => throw _away),
          ],
          (c) =>
              ValvesService(c)
                  .targets(ValveTargetsQuery(modelId: _libreChat.single.id)),
        ),
      };

  /// What the window is told in place of a failure.
  final told = <String, void Function(Object?)>{
    // The switches are left out, and come with the next `models.changed`.
    "LibreChat's switches in the message box": (answer) =>
        check(answer)
            .isA<LibreChatComposer>()
            .has((it) => it.webSearchToolId, 'web search')
            .isNull(),
    for (final name in [
      'Integrations',
      'Integrations, what the account may do known',
    ])
      name: (answer) => check(answer).isA<PersonalConnections>()
        ..has((it) => it.failed, 'failed').isTrue()
        ..has((it) => it.access, 'access').equals(PersonalAccess.allowed),
    // As before: its place shows the usual sign.
    "a model's picture": (answer) =>
        check(answer)
            .isA<RpcError>()
            .has((it) => it.code, 'code')
            .equals(ConduitErrorCodes.notFound),
  };

  for (final MapEntry(key: name, value: (overrides, read)) in reads.entries) {
    test('$name: the first failure is the answer', () {
      fakeAsync((time) {
        final container = ProviderContainer(
          retry: daemonProviderRetry,
          overrides: overrides,
        );
        addTearDown(container.dispose);
        Object? answer;
        var isError = false;
        read(container).then(
          (value) => answer = value,
          onError: (Object error) {
            answer = error;
            isError = true;
          },
        );
        time.elapse(const Duration(milliseconds: 100));

        final expected = told[name];
        if (expected == null) {
          check(isError, because: '$answer').isTrue();
        } else {
          expected(answer);
        }
      });
    });
  }

  test("LibreChat's switches are asked for again once its server says what it "
      'has', () {
    fakeAsync((time) {
      var away = true;
      final events = EventBus();
      final container = ProviderContainer(
        retry: daemonProviderRetry,
        overrides: [
          modelsProvider.overrideWith(_Models.new),
          libreChatCapabilitiesProvider.overrideWith(
            (ref) async => away ? throw _away : LibreChatCapabilities.minimal,
          ),
        ],
      );
      addTearDown(container.dispose);
      final models = ModelsService(container, events: events);
      addTearDown(models.dispose);
      time.elapse(const Duration(milliseconds: 100));
      var changes = 0;
      events.tap((event, _, _) {
        if (event == ConduitEventSpecs.modelsChanged.name) changes++;
      });

      time.elapse(const Duration(seconds: 2));
      check(changes).equals(0);
      away = false;
      time.elapse(const Duration(seconds: 10));
      check(changes).equals(1);
    });
  });

  for (final (what, change, web)
      in <(String, Future<HermesCatalog> Function(HermesAdminService), bool)>[
        (
          'a toolset switched on Hermes stays switched, and all else listed,',
          (admin) => admin.setToolset(
            const HermesToolsetToggle(name: 'web', enabled: false),
          ),
          false,
        ),
        (
          "Hermes's skills read again leave all of them listed",
          (admin) => admin.reloadSkills(const HermesConnectionRef()),
          true,
        ),
      ]) {
    test("$what when the catalog can't be read after it", () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = await FakeHermesGateway.start();
      addTearDown(gateway.close);
      gateway.answers['tools.list'] = (_) => {
        'sections': [
          {'name': 'web', 'label': 'Web', 'enabled': true},
          {'name': 'files', 'label': 'Files', 'enabled': true},
        ],
      };
      gateway.answers['skills.manage'] = (_) => {
        'skills': ['tides'],
      };
      gateway.answers['commands.catalog'] = (_) => {
        'pairs': [
          ['/tides', 'When it is low'],
        ],
      };
      // Gone as soon as it took the change.
      for (final taken in [
        'tools.configure',
        'skills.reload',
        'reload.skills',
      ]) {
        gateway.answers[taken] = (_) {
          for (final read in [
            'tools.list',
            'skills.manage',
            'commands.catalog',
          ]) {
            gateway.answers[read] = (_) =>
                const FakeRpcRefusal(5000, 'starting again');
          }
          return <String, Object?>{};
        };
      }
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: gateway.baseUrl,
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.legacyToken,
          desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
        ),
      );
      addTearDown(service.close);
      final container = ProviderContainer(
        retry: daemonProviderRetry,
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          hermesConfigProvider.overrideWith(_HermesOn.new),
        ],
      );
      addTearDown(container.dispose);
      final admin = HermesAdminService(container);
      void lists(HermesCatalog catalog, {required bool web}) {
        check({for (final set in catalog.toolsets) set.name: set.enabled})
            .deepEquals({'web': web, 'files': true});
        check(catalog.skills.map((skill) => skill.name)).deepEquals(['tides']);
        check(catalog.commands.map((command) => command.name))
            .deepEquals(['tides']);
      }

      lists(await admin.catalog(), web: true);
      lists(await change(admin), web: web);
      // Once more, still not read: from what the answer before said.
      lists(await change(admin), web: web);
      await check(admin.catalog()).throws<Object>();
    });
  }
}
