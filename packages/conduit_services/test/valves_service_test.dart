@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What a valve form's text means for each valve type.
void main() {
  const toggle = <String, dynamic>{'type': 'boolean', 'title': 'Enabled'};

  test("a chat's valve targets read for one account are not the next one's",
      () async {
    var account = Object();
    final listed = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        modelsProvider.overrideWith(() => _Models(listed.future)),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    final reading = ValvesService(
      container,
    ).targets(const ValveTargetsQuery(modelId: 'private-pipe'));
    // Another account signs in while the model is looked up.
    account = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    listed.complete();
    await expectLater(
      reading,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  test('a form read for one account is not saved into the next one', () async {
    const server = ServerConfig(
      id: 'test',
      name: 'Test',
      url: 'http://localhost:0',
    );
    var user = 'user-a';
    final posted = <Object?>[];
    final api = ApiService(
      serverConfig: server,
      workerManager: WorkerManager(),
      authToken: null,
    );
    api.dio.interceptors.clear();
    api.dio.httpClientAdapter = _Server((request) {
      if (request.path.endsWith('/spec')) {
        return const {
          'properties': {
            'greeting': {'type': 'string'},
          },
        };
      }
      if (request.method == 'GET') return const {'greeting': 'hello'};
      posted.add(request.data);
      return request.data;
    });
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => server),
        authTokenProvider3.overrideWith((ref) => 'token-$user'),
        currentUserProvider2.overrideWith(
          (ref) => User(
            id: user,
            username: user,
            email: '$user@example.com',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        userPermissionsProvider.overrideWith(
          (ref) => const <String, dynamic>{},
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    final service = ValvesService(container);
    const form = ValvesRef(kind: ValveTargetKind.tool, id: 'shared_tool');
    const save = ValvesSave(
      kind: ValveTargetKind.tool,
      id: 'shared_tool',
      values: [ValveEdit(key: 'greeting', isDefault: false, text: 'ahoy')],
    );
    expect((await service.get(form)).phase, ValvesPhase.ready);

    // Another account with the same tool is in use before Save arrives.
    user = 'user-b';
    container
      ..invalidate(authTokenProvider3)
      ..invalidate(currentUserProvider2)
      ..invalidate(openWebUiAuthSessionEpochProvider);
    expect((await service.save(save)).phase, ValvesPhase.ownerChanged);
    expect(posted, isEmpty);

    // Read again for the account in use, the form is its own to save.
    expect((await service.get(form)).phase, ValvesPhase.ready);
    expect((await service.save(save)).phase, ValvesPhase.ready);
    expect(posted, [
      {'greeting': 'ahoy'},
    ]);
  });

  test('a form refused for a server set to Always says so each time it is '
      'read, while one that fails otherwise is a failed form', () async {
    const server = ServerConfig(
      id: 'test',
      name: 'Test',
      url: 'https://valves.internal.lan',
    );
    final router = TailscaleRouter.instance
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    addTearDown(router.reset);
    var always = true;
    final api = ApiService(
      serverConfig: server,
      workerManager: WorkerManager(),
      authToken: null,
    );
    api.dio.interceptors.clear();
    // Each request asks the router for its route, as dart:io does.
    api.dio.httpClientAdapter = _Server((request) {
      router.setServerOverrides([
        (
          url: server.url,
          routing: always
              ? ServerTailscaleRouting.always
              : ServerTailscaleRouting.auto,
        ),
      ]);
      router.findProxyForUri(request.uri);
      throw StateError('the server is down');
    });
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => server),
        authTokenProvider3.overrideWith((ref) => 'token'),
        currentUserProvider2.overrideWith(
          (ref) => const User(
            id: 'user-a',
            username: 'user-a',
            email: 'user-a@example.com',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        userPermissionsProvider.overrideWith(
          (ref) => const <String, dynamic>{},
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    final service = ValvesService(container);
    const form = ValvesRef(kind: ValveTargetKind.tool, id: 'shared_tool');
    for (final ask in ['first', 'Retry']) {
      // The form shown before is let go before Retry is pressed.
      await pumpEventQueue();
      await expectLater(
        withTailscaleRefusals(() => service.get(form)),
        throwsA(
          isA<RpcError>()
              .having(
                (e) => e.code,
                'code',
                ConduitErrorCodes.tailscaleNotConnected,
              )
              .having((e) => e.args['routing'], 'routing', 'always'),
        ),
        reason: ask,
      );
    }

    always = false;
    await pumpEventQueue();
    final failed = await withTailscaleRefusals(() => service.get(form));
    expect(failed.phase, ValvesPhase.loadFailed);
  });

  test('reads of one form that overlap, and a save whose form is read '
      'again, each say a refusal for a server set to Always', () async {
    const server = ServerConfig(
      id: 'test',
      name: 'Test',
      url: 'https://valves.internal.lan',
    );
    final router = TailscaleRouter.instance
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    addTearDown(router.reset);
    var always = false;
    final api = ApiService(
      serverConfig: server,
      workerManager: WorkerManager(),
      authToken: null,
    );
    api.dio.interceptors.clear();
    // Each request asks the router for its route, as dart:io does.
    api.dio.httpClientAdapter = _Server((request) {
      router.setServerOverrides([
        (
          url: server.url,
          routing: always
              ? ServerTailscaleRouting.always
              : ServerTailscaleRouting.auto,
        ),
      ]);
      router.findProxyForUri(request.uri);
      if (request.path.endsWith('/spec')) {
        return const {
          'properties': {
            'greeting': {'type': 'string'},
          },
        };
      }
      return const {'greeting': 'hello'};
    });
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => server),
        authTokenProvider3.overrideWith((ref) => 'token'),
        currentUserProvider2.overrideWith(
          (ref) => const User(
            id: 'user-a',
            username: 'user-a',
            email: 'user-a@example.com',
            role: 'user',
          ),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        userPermissionsProvider.overrideWith(
          (ref) => const <String, dynamic>{},
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    final service = ValvesService(container);
    const form = ValvesRef(kind: ValveTargetKind.tool, id: 'shared_tool');
    final refused = throwsA(
      isA<RpcError>()
          .having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.tailscaleNotConnected,
          )
          .having((e) => e.args['routing'], 'routing', 'always'),
    );

    expect((await service.get(form)).phase, ValvesPhase.ready);
    // The form shown is let go; Save reads it again, refused.
    await pumpEventQueue();
    always = true;
    await expectLater(
      withTailscaleRefusals(
        () => service.save(
          const ValvesSave(
            kind: ValveTargetKind.tool,
            id: 'shared_tool',
            values: [
              ValveEdit(key: 'greeting', isDefault: false, text: 'ahoy'),
            ],
          ),
        ),
      ),
      refused,
      reason: 'save',
    );

    await pumpEventQueue();
    await Future.wait([
      expectLater(
        withTailscaleRefusals(() => service.get(form)),
        refused,
        reason: 'first',
      ),
      expectLater(
        withTailscaleRefusals(() => service.get(form)),
        refused,
        reason: 'joined',
      ),
    ]);
  });

  test('a switch reads true and false, in any case and spacing', () {
    expect(ValvesService.typed(toggle, ' TRUE ', false), isTrue);
    expect(ValvesService.typed(toggle, 'false', true), isFalse);
    expect(ValvesService.typed(toggle, ' False\n', true), isFalse);
  });

  test('a switch keeps its value when the text is neither', () {
    expect(ValvesService.typed(toggle, 'yes', true), isTrue);
    expect(ValvesService.typed(toggle, '', true), isTrue);
    expect(ValvesService.typed(toggle, 'off', false), isFalse);
  });
}

/// A server's models, listed once [listed] completes.
final class _Models extends Models {
  _Models(this.listed);

  final Future<void> listed;

  @override
  Future<List<core.Model>> build() async {
    await listed;
    return const <core.Model>[
      core.Model(id: 'private-pipe', name: 'Private pipe'),
    ];
  }
}

class _Server implements HttpClientAdapter {
  _Server(this.answer);

  final Object? Function(RequestOptions request) answer;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody(
    Stream.value(Uint8List.fromList(utf8.encode(jsonEncode(answer(options))))),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}
