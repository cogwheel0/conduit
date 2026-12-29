import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatTurnModel;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesDesktopModel;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show libreChatCatalog;
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatApiServiceProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';
import 'model_catalog_fixture.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

const _cached = Model(id: 'cached-model', name: 'Cached model');

final class _Storage implements OptimizedStorageService {
  _Storage(this.cached);
  final List<Model> cached;
  @override
  Future<List<Model>> getLocalModels() async => cached;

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

final class _Api extends ApiService {
  _Api(WorkerManager workerManager)
    : super(serverConfig: _server, workerManager: workerManager);

  var calls = 0;
  List<Model>? response;
  int? status;

  /// What the next answers wait for.
  Completer<void>? held;
  final started = Completer<void>();

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls++;
    final answer = response;
    await held?.future;
    if (!started.isCompleted) started.complete();
    if (answer case final models?) return models;
    if (status case final code?) {
      final request = RequestOptions(path: '/api/models');
      throw DioException.badResponse(
        statusCode: code,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: code),
      );
    }
    throw DioException.connectionError(
      requestOptions: RequestOptions(path: '/api/models'),
      reason: 'No route to host',
    );
  }
}

/// An account without a default of its own, on a server (0.13.5) whose group
/// default the account may not use, and whose own it may.
final class _Settings implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    options.path.endsWith('/api/config')
        ? '{"default_models":"not-theirs","fallback_default_models":"cached-model"}'
        : '{}',
    200,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _Hermes extends HermesConfigController {
  _Hermes(this.enabled, {this.gateway = false});
  final bool enabled;
  final bool gateway;

  @override
  HermesConfig build() => HermesConfig(
    enabled: enabled,
    mode: gateway
        ? HermesBackendMode.desktopGateway
        : HermesBackendMode.responsesApi,
    baseUrl: 'https://hermes.example/v1',
    apiKey: 'synthetic',
  );
}

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();

  int reads = 0;

  @override
  Future<void> refresh() async => reads++;
}

Future<(ProviderContainer, _Api, List<Object>)> _setup({
  required bool hermes,
  List<Model> cached = const [_cached],
  String Function()? token,
  bool Function()? online,
  Future<List<Model>> Function()? gateway,
  Future<List<Model>> Function()? libreChat,
  Duration? Function(int, Object)? retry,
}) async {
  final workerManager = WorkerManager();
  final api = _Api(workerManager);
  final escaped = <Object>[];
  late ProviderContainer container;
  // The container reports to the zone it was made in, as a host's does.
  runZonedGuarded(() {
    container = ProviderContainer(
      retry: retry,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_Preferred.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWith((_) => token?.call() ?? 'token'),
        activeServerProvider.overrideWith((ref) async => _server),
        apiServiceProvider.overrideWithValue(api),
        optimizedStorageServiceProvider.overrideWithValue(_Storage(cached)),
        hermesConfigProvider.overrideWith(
          () => _Hermes(hermes, gateway: gateway != null),
        ),
        isOnlineProvider.overrideWith((_) => online?.call() ?? true),
        if (gateway != null) ...[
          hermesApiServiceProvider.overrideWithValue(null),
          hermesDesktopModelsProvider.overrideWith((_) => gateway()),
        ],
        if (libreChat != null) ...[
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatApiServiceProvider.overrideWithValue(null),
          libreChatModelCatalogProvider.overrideWith((_) => libreChat()),
        ],
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        activeConversationProvider.overrideWith(_OpenChat.new),
        appSettingsProvider.overrideWithValue(const AppSettings()),
      ],
    );
  }, (error, _) => escaped.add(error));
  addTearDown(() {
    container.dispose();
    api.dispose();
    workerManager.dispose();
  });
  await container.read(activeServerProvider.future);

  return (container, api, escaped);
}

void main() {
  for (final row
      in (modelCatalog['refresh'] as List).cast<Map<String, dynamic>>()) {
    test('model catalog / ${row['case']}', () async {
      final (container, api, escaped) = await _setup(
        hermes: false,
        cached: cachedCatalog,
      );
      api.status = row['status'] as int?;
      if (row['response'] case final List response) {
        api.response = catalogRows(response);
      } else if (api.status == null) {
        expect(row['failure'], 'connection');
      }
      final initial = await container.read(modelsProvider.future);
      expect(initial.map((m) => m.id), modelCatalog['visible']);
      await api.started.future;
      await container.pump();
      Iterable<String> visible() =>
          container.read(modelsProvider).requireValue.map((m) => m.id);
      expect(visible(), row['after']);
      api.response = catalogRows(row['retry'] as List);
      final notifier = container.read(modelsProvider.notifier);
      await Future.wait([notifier.retryAfterPull(), notifier.retryAfterPull()]);
      await notifier.retryAfterPull();
      expect(visible(), row['final']);
      expect(api.calls, row['calls']);
      expect(escaped, isEmpty);
    });
  }

  test('a first list that could not be read is told at once, and is read again '
      'behind that until it is there', () {
    onFakeTime(() async {
      final (container, api, _) = await _setup(hermes: false, cached: const []);
      api.status = 503;
      final began = clock.now();
      await check(container.read(modelsProvider.future)).throws<DioException>();
      check(clock.now()).equals(began);
      check(container.read(modelsProvider).isLoading).isFalse();

      // Somebody who asks between two tries has the server asked now.
      await Future<void>.delayed(const Duration(seconds: 2));
      final tries = api.calls;
      check(tries).isGreaterThan(2);
      await container.read(modelsProvider.notifier).readAgain(asked: true);
      check(api.calls).equals(tries + 1);
      check(container.read(modelsProvider).hasValue).isFalse();

      api.response = const [_cached];
      await Future<void>.delayed(const Duration(seconds: 7));
      check(container.read(modelsProvider).value).isNotNull().length.equals(1);
      final there = api.calls;
      await Future<void>.delayed(const Duration(minutes: 1));
      check(api.calls).equals(there);
    });
  });

  test('a list that fails after a change of account is read again too, though '
      'the one before is still held', () {
    onFakeTime(() async {
      final (container, api, _) = await _setup(hermes: false, cached: const []);
      api.response = const [_cached];
      await container.read(modelsProvider.future);
      api
        ..response = null
        ..status = 503;
      container.invalidate(modelsProvider);
      await check(container.read(modelsProvider.future)).throws<DioException>();
      check(container.read(modelsProvider).hasValue).isTrue();

      api
        ..status = null
        ..response = const [_cached];
      await Future<void>.delayed(const Duration(seconds: 7));
      check(container.read(modelsProvider).hasError).isFalse();
    });
  });

  test(
    'a repeat asks the server alone, also while the device seems offline',
    () {
      onFakeTime(() async {
        final (container, api, _) = await _setup(
          hermes: false,
          cached: const [],
          online: () => false,
        );
        api.status = 503;
        container.read(modelsProvider.future).ignore();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(api.calls).equals(11);
        final direct =
            container.read(directModelDiscoveryProvider.notifier) as _Discovery;
        check(direct.reads).equals(0);
      });
    },
  );

  for (final older in [false, true]) {
    test('who asks for the list anew does not wait for a repeat'
        "${older ? ', nor once an older one has ended' : ''}", () {
      onFakeTime(() async {
        final (container, api, _) = await _setup(
          hermes: false,
          cached: const [],
        );
        api.status = 503;
        container.read(modelsProvider.future).ignore();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        check(api.calls).equals(1);
        // The next try is never answered.
        final first = api.held = Completer<void>();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        check(api.calls).equals(2);
        if (older) {
          api.held = null;
          container.invalidate(modelsProvider);
          container.read(modelsProvider.future).ignore();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          check(api.calls).equals(3);
          api.held = Completer<void>();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          check(api.calls).equals(4);
          first.complete();
          await Future<void>.delayed(Duration.zero);
        }
        api
          ..held = null
          ..response = const [_cached];
        final began = clock.now();
        await container.read(modelsProvider.notifier).readAgain(asked: true);
        check(clock.now()).equals(began);
        check(container.read(modelsProvider).value).isNotNull().length.equals(1);
      });
    });
  }

  for (final held in [false, true]) {
    test('a list the host would not read again is not read again'
        '${held ? ', though the one before is still held' : ''}', () {
      onFakeTime(() async {
        final (container, api, _) = await _setup(
          hermes: false,
          cached: const [],
          retry: (count, error) =>
              error is DioException && error.response?.statusCode == 403
              ? null
              : ProviderContainer.defaultRetry(count, error),
        );
        if (held) {
          api.response = const [_cached];
          await container.read(modelsProvider.future);
          api
            ..response = null
            ..calls = 0;
          container.invalidate(modelsProvider);
        }
        api.status = 503;
        container.read(modelsProvider.future).ignore();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(api.calls).equals(3);
        api.status = 403;
        await Future<void>.delayed(const Duration(minutes: 1));
        check(api.calls).equals(4);
      });
    });
  }

  test('a first list that is never there is not asked for without end', () {
    onFakeTime(() async {
      final (container, api, _) = await _setup(hermes: false, cached: const []);
      api.status = 503;
      container.read(modelsProvider.future).ignore();
      await Future<void>.delayed(const Duration(minutes: 1));
      check(api.calls).equals(11);
      await Future<void>.delayed(const Duration(minutes: 10));
      check(api.calls).equals(11);
    });
  });

  test('a change of session retires a failed catalog read', () async {
    var token = 'first';
    final (container, api, _) = await _setup(hermes: true, token: () => token);
    await container.read(modelsProvider.future);
    await api.started.future;
    await container.pump();
    token = 'second';
    container.invalidate(authTokenProvider3);
    await container.read(modelsProvider.notifier).retryAfterPull();
    check(api.calls).equals(1);
  });

  for (final (hermes, status) in [
    (false, null),
    (true, null),
    (true, 503),
    (true, 403),
  ]) {
    test(
      'catalog recovery with Hermes enabled=$hermes and status=$status',
      () async {
        final (container, api, escaped) = await _setup(hermes: hermes);
        api.status = status;
        // As a headless host reads it: a listener held for the read only.
        final subscription = container.listen<Future<List<Model>>>(
          modelsProvider.future,
          (_, _) {},
        );
        final List<Model> models;
        try {
          models = await subscription.read();
        } finally {
          subscription.close();
        }
        check(models.first.id).equals(_cached.id);
        check(models.length).equals(hermes ? 2 : 1);

        // The refresh behind the cached list runs and fails.
        await api.started.future;
        await container.pump();
        check(escaped).isEmpty();
        final notifier = container.read(modelsProvider.notifier);
        if (status == 403) {
          await notifier.retryAfterPull();
          check(api.calls).equals(1);
          check(container.read(modelsProvider).value!.contains(_cached))
              .isFalse();
          return;
        }
        check(container.read(modelsProvider).value)
            .isNotNull()
            .deepEquals(models);
        const fresh = Model(id: 'new', name: 'Fresh');
        api.response = const [fresh];
        await Future.wait([
          notifier.retryAfterPull(),
          notifier.retryAfterPull(),
        ]);
        check(container.read(modelsProvider).requireValue.first).equals(fresh);
        await notifier.retryAfterPull();
        check(api.calls).equals(2);

        // A successful empty list is authoritative.
        api.response = const [];
        await notifier.refresh();
        check(container.read(modelsProvider).requireValue.contains(fresh))
            .isFalse();
      },
    );
  }

  group('read again for the picker', () {
    const fresh = Model(id: 'new', name: 'Fresh');
    List<String> shown(ProviderContainer container) => [
      for (final model in container.read(modelsProvider).value!) model.id,
    ];

    /// The list from the device, and behind it the server's: [first].
    Future<(ProviderContainer, _Api, Models)> opened({
      List<Model> first = const [_cached],
      String Function()? token,
      bool Function()? online,
    }) async {
      final (container, api, _) = await _setup(
        hermes: false,
        token: token,
        online: online,
      );
      api.response = first;
      await container.read(modelsProvider.future);
      await Future<void>.delayed(Duration.zero);
      check(api.calls).equals(1);
      return (container, api, container.read(modelsProvider.notifier));
    }

    test('once it is a minute old, at once where it is asked for, and once '
        'for all who ask together', () {
      onFakeTime(() async {
        final (container, api, models) = await opened();
        api.response = const [_cached, fresh];
        await Future<void>.delayed(const Duration(seconds: 50));
        await models.readAgain();
        check(api.calls).equals(1);
        await Future<void>.delayed(const Duration(seconds: 10));
        await Future.wait([models.readAgain(), models.readAgain()]);
        check(api.calls).equals(2);
        check(shown(container)).deepEquals(['cached-model', 'new']);
        await models.readAgain();
        check(api.calls).equals(2);
        await models.readAgain(asked: true);
        check(api.calls).equals(3);
      });
    });

    test('not while the device is offline', () {
      onFakeTime(() async {
        final (_, api, models) = await opened(online: () => false);
        await Future<void>.delayed(const Duration(minutes: 2));
        await models.readAgain(asked: true);
        check(api.calls).equals(1);
      });
    });

    for (final status in [null, 403, 503]) {
      test('a read that fails (${status ?? 'no answer'}) leaves the list, and '
          'is not asked for again within the minute', () {
        onFakeTime(() async {
          final (container, api, models) = await opened();
          api
            ..response = null
            ..status = status;
          await Future<void>.delayed(const Duration(minutes: 2));
          await models.readAgain();
          await models.readAgain();
          check(api.calls).equals(2);
          check(container.read(modelsProvider).hasError).isFalse();
          check(shown(container)).deepEquals(['cached-model']);
        });
      });
    }

    test('an answer for the account before is not taken', () {
      onFakeTime(() async {
        var token = 'first';
        final (container, api, models) = await opened(token: () => token);
        await Future<void>.delayed(const Duration(minutes: 2));
        final held = api.held = Completer<void>();
        api.response = const [Model(id: 'theirs', name: 'Theirs')];
        final reading = models.readAgain();
        await Future<void>.delayed(Duration.zero);
        check(api.calls).equals(2);
        token = 'second';
        container.invalidate(authTokenProvider3);
        await container.read(modelsProvider.future);
        api
          ..held = null
          ..response = const [fresh];
        held.complete();
        await reading;
        await Future<void>.delayed(const Duration(seconds: 1));
        check(shown(container)).not((it) => it.contains('theirs'));
        await models.readAgain(asked: true);
        check(shown(container)).deepEquals(['new']);
      });
    });

    test('a server that had models and answers with none is asked once more '
        'before that is taken', () {
      for (final comesBack in [true, false]) {
        onFakeTime(() async {
          // As the app starts beside the server.
          final (container, api, models) = await opened(first: const []);
          check(shown(container)).deepEquals(['cached-model']);
          check(models.openWebUiHasNone).isFalse();
          if (comesBack) api.response = const [_cached, fresh];
          await Future<void>.delayed(const Duration(seconds: 6));
          check(api.calls).equals(2);
          check(shown(container))
              .deepEquals(comesBack ? ['cached-model', 'new'] : []);
          check(models.openWebUiHasNone).equals(!comesBack);
          // With none, the next look at the list waits for no minute, also
          // after one that failed.
          api.response = comesBack ? api.response : null;
          for (var i = 0; i < 3; i++) {
            await models.readAgain();
          }
          check(api.calls).equals(comesBack ? 2 : 5);
        });
      }
    });

    test(
      'the first answer after a failed start is held too when it is empty',
      () {
        onFakeTime(() async {
          final (container, api, _) = await _setup(hermes: false);
          api.status = 503;
          final models = container.read(modelsProvider.notifier);
          await container.read(modelsProvider.future);
          await Future<void>.delayed(Duration.zero);
          check(api.calls).equals(1);
          // Up again, but its own providers are not there yet.
          api.response = const [];
          await models.retryAfterPull();
          check(api.calls).equals(2);
          check(shown(container)).deepEquals(['cached-model']);
          api.response = const [_cached, fresh];
          await Future<void>.delayed(const Duration(seconds: 6));
          check(shown(container)).deepEquals(['cached-model', 'new']);
        });
      },
    );

    test('is not taken for done by a list put together from the device', () {
      onFakeTime(() async {
        final (container, api, models) = await opened();
        // A Direct connection's models arrive: the list is built again.
        api.response = const [_cached, fresh];
        container.invalidate(modelsProvider);
        await models.readAgain(asked: true);
        check(api.calls).equals(2);
        check(shown(container)).deepEquals(['cached-model', 'new']);
      });
    });

    test('is not taken for done by a read of the account before', () {
      onFakeTime(() async {
        var token = 'first';
        final (container, api, models) = await opened(token: () => token);
        final held = api.held = Completer<void>();
        final before = models.readAgain(asked: true);
        await Future<void>.delayed(Duration.zero);
        check(api.calls).equals(2);
        token = 'second';
        container.invalidate(authTokenProvider3);
        final direct =
            container.read(directModelDiscoveryProvider.notifier) as _Discovery;
        final reads = direct.reads;
        final reading = models.readAgain(asked: true);
        await Future<void>.delayed(const Duration(seconds: 1));
        check(direct.reads).equals(reads + 1);
        held.complete();
        await Future.wait([before, reading]);
      });
    });

    test('asks for the models once, also where the default model and a chat\'s '
        'hidden one are looked up again', () {
      onFakeTime(() async {
        const hidden = Model(
          id: 'hidden',
          name: 'Hidden',
          metadata: {'hidden': true},
        );
        final (container, api, _) = await _setup(hermes: false);
        api
          ..response = const [_cached, hidden]
          ..dio.httpClientAdapter = _Settings();
        container
          ..read(hermesSecretsLoadingProvider.notifier).set(false)
          ..listen(defaultModelProvider, (_, _) {});
        await Future<void>.delayed(const Duration(seconds: 5));
        check(container.read(defaultModelProvider).value).equals(_cached);
        check(because: 'at the start', api.calls).equals(1);

        Future<void> look() async {
          await Future<void>.delayed(const Duration(minutes: 2));
          await container.read(modelsProvider.notifier).readAgain();
          await Future<void>.delayed(const Duration(seconds: 5));
        }

        final before = container.read(modelsProvider).value;
        await look();
        check(because: 'nothing new', api.calls).equals(2);
        check(container.read(modelsProvider).value).identicalTo(before);

        api.response = const [fresh, hidden, _cached];
        await look();
        check(because: 'another model', api.calls).equals(3);
        check(shown(container)).deepEquals(['new', 'cached-model']);
        check(container.read(defaultModelProvider).value).equals(_cached);

        // In a chat saved with a model the picker leaves out.
        container
            .read(activeConversationProvider.notifier)
            .set(
              withChatStorageProvenance(
                Conversation(
                  id: 'chat',
                  title: 'Chat',
                  model: hidden.id,
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                ),
                ChatStorageKind.openWebUi,
              ),
            );
        api.response = const [_cached, hidden];
        await look();
        check(
          because: 'a hidden model',
          container.read(selectedModelProvider),
        ).equals(hidden);
        check(because: 'a hidden model', api.calls).equals(4);
      });
    });

    for (final cached in [true, false]) {
      test('a chat\'s model that is not in the list just read is asked for '
          'once${cached ? ', behind the list kept on the device too' : ''}', () {
        onFakeTime(() async {
          final (container, api, _) = await _setup(
            hermes: false,
            cached: [if (cached) _cached],
          );
          api
            ..response = const [_cached]
            ..dio.httpClientAdapter = _Settings();
          container.read(hermesSecretsLoadingProvider.notifier).set(false);
          Future<Model?> modelOf(String chatId, String model) async {
            container
                .read(activeConversationProvider.notifier)
                .set(
                  withChatStorageProvenance(
                    Conversation(
                      id: chatId,
                      title: 'Chat',
                      model: model,
                      createdAt: DateTime.utc(2026),
                      updatedAt: DateTime.utc(2026),
                    ),
                    ChatStorageKind.openWebUi,
                  ),
                );
            final chat = container.read(activeConversationProvider);
            final found = chatTurnModel(container, chat);
            return found is Future<Model?> ? await found : found;
          }

          // Asked for while the first list is on its way, then again and again.
          container
            ..listen(modelsProvider, (_, _) {})
            ..listen(defaultModelProvider, (_, _) {});
          for (var time = 0; time < 3; time++) {
            check(await modelOf('chat', 'gone')).equals(_cached);
            await Future<void>.delayed(const Duration(seconds: 5));
          }
          check(because: 'the list, and the gone model', api.calls).equals(2);

          // Added to the server a moment ago: the list does not have it yet.
          api.response = const [_cached, fresh];
          check(await modelOf('other', fresh.id)).equals(fresh);
          check(because: 'the new model', api.calls).equals(3);
          check(await modelOf('chat', 'gone')).equals(_cached);
          check(await modelOf('other', fresh.id)).equals(fresh);
          check(because: 'both known', api.calls).equals(3);

          // A list read again, though it is the same, asks for the gone once.
          api.response = const [_cached];
          await Future<void>.delayed(const Duration(minutes: 2));
          await container.read(modelsProvider.notifier).readAgain();
          for (var time = 0; time < 2; time++) {
            check(await modelOf('chat', 'gone')).equals(_cached);
          }
          check(because: 'a newer list', api.calls).equals(5);

          // Out of reach by the time it is opened again, what was known stands.
          check(await modelOf('third', _cached.id)).equals(_cached);
          await Future<void>.delayed(const Duration(minutes: 2));
          await container.read(modelsProvider.notifier).readAgain();
          await Future<void>.delayed(const Duration(minutes: 2));
          api.response = null;
          check(await modelOf('chat', 'gone')).equals(_cached);
        });
      });
    }

    test('LibreChat\'s and a Hermes gateway\'s lists too, each kept when its '
        'read fails', () {
      final own = libreChatCatalog(
        endpoints: const {'openAI': <String, dynamic>{}},
        startupConfig: const {},
        models: const {
          'openAI': ['harbor'],
        },
      ).single;
      final agent = hermesDesktopModel(
        modelId: 'gull',
        name: 'Gull',
        provider: 'nest',
      );
      for (final (backend, model) in [('librechat', own), ('hermes', agent)]) {
        onFakeTime(() async {
          var reads = 0;
          var fails = false;
          Completer<void>? held;
          Future<List<Model>> list() async {
            reads++;
            await held?.future;
            return fails ? throw StateError('unreachable') : [model];
          }

          final (container, _, _) = await _setup(
            hermes: backend == 'hermes',
            cached: const [],
            libreChat: backend == 'librechat' ? list : null,
            gateway: backend == 'hermes' ? list : null,
          );
          container.listen(modelsProvider, (_, _) {}, onError: (_, _) {});
          await Future<void>.delayed(const Duration(minutes: 2));
          check(because: backend, shown(container)).contains(model.id);
          final before = reads;
          fails = true;
          await container.read(modelsProvider.notifier).readAgain();
          await Future<void>.delayed(const Duration(seconds: 1));
          if (backend == 'librechat') {
            await container.read(modelsProvider.notifier).readAgain();
          }
          check(because: backend, reads).equals(before + 1);
          check(because: backend, shown(container)).contains(model.id);

          // One still under way is shared, however often it is asked for.
          fails = false;
          held = Completer<void>();
          for (var i = 0; i < 3; i++) {
            unawaited(
              container.read(modelsProvider.notifier).readAgain(asked: true),
            );
            await Future<void>.delayed(const Duration(seconds: 1));
          }
          check(because: backend, reads).equals(before + 2);
          held.complete();
        });
      }
    });
  });
}
