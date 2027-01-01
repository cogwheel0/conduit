import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/features/workspace/providers/workspace_model_relationships.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'pier',
  name: 'Pier',
  url: 'https://pier.example',
);

/// Open WebUI's own words to anybody but an admin (`get_admin_user`).
const _refusal = {
  'detail':
      'You do not have permission to access this resource. '
      'Please contact your administrator for assistance.',
};

Map<String, Object?> _listed(
  String id, {
  Map<String, Object?> also = const {},
  bool hidden = false,
}) => {
  'id': id,
  'name': 'Name of $id',
  'object': 'model',
  'owned_by': 'ollama',
  'info': {
    'id': id,
    'meta': {'hidden': hidden},
  },
  ...also,
};

/// A server as Open WebUI is: `/api/v1/models/base` is an admin's alone, and
/// `/api/models` lists to each account what it may use.
final class _OpenWebUi implements HttpClientAdapter {
  _OpenWebUi({required this.admin});

  final bool admin;
  int status = 200;
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    return switch (options.path) {
      _ when status != 200 => _json(_refusal, status),
      '/api/v1/models/base' when admin => _json([
        {'id': 'saved', 'name': 'Saved', 'user_id': 'u'},
      ]),
      '/api/v1/models/base' => _json(_refusal, 401),
      '/api/models' => _json({
        'data': [
          _listed('tide'),
          _listed('guide', also: {'preset': true}),
          _listed('either', also: {'owned_by': 'router'}),
          _listed('arena', also: {'owned_by': 'arena'}),
          _listed('shell', also: {'owned_by': 'machine'}),
          _listed('laptop', also: {'owner_id': 'wren'}),
          _listed('browser', also: {'direct': true}),
          _listed('reef', hidden: true),
          {'id': 'plain', 'name': '', 'owned_by': 'openai'},
        ],
      }),
      _ => throw StateError('unexpected ${options.path}'),
    };
  }

  static ResponseBody _json(Object body, [int status = 200]) =>
      ResponseBody.fromBytes(
        utf8.encode(jsonEncode(body)),
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  void close({bool force = false}) {}
}

void main() {
  late WorkerManager workers;
  setUp(() => workers = WorkerManager(maxConcurrentTasks: 1));
  tearDown(() => workers.dispose());

  Future<List<String>> offered(
    _OpenWebUi server, {
    Map<String, Object?> workspace = const {'models': true},
  }) async {
    final api = ApiService(serverConfig: _server, workerManager: workers);
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => _server),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(
          User(
            id: 'wren',
            username: 'wren',
            email: 'wren@pier.example',
            name: 'Wren',
            role: server.admin ? 'admin' : 'user',
          ),
        ),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => server.admin
              ? WorkspaceCapabilities.all
              : WorkspaceCapabilities.fromPermissions({'workspace': workspace}),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    final listening = container.listen(workspaceBaseModelsProvider, (_, _) {});
    try {
      return [
        for (final option in await container.read(
          workspaceBaseModelsProvider.future,
        ))
          '${option.id}: ${option.label}',
      ];
    } finally {
      listening.close();
    }
  }

  test('an account without admin rights is offered the models it may use, as '
      'on the web page', () async {
    final server = _OpenWebUi(admin: false);
    check(await offered(server))
        .deepEquals(['tide: Name of tide', 'plain: plain']);
    // An admin's list is never asked for.
    check(server.asked).deepEquals(['/api/models']);
  });

  test('the hidden ones, too, with the right to them', () async {
    check(
      await offered(
        _OpenWebUi(admin: false),
        workspace: {'models': true, 'models_hidden': true},
      ),
    ).deepEquals([
      'tide: Name of tide',
      'reef: Name of reef',
      'plain: plain',
    ]);
  });

  test("an admin's list stays the server's list of base models", () async {
    final server = _OpenWebUi(admin: true);
    check(await offered(server)).deepEquals(['saved: Saved']);
    check(server.asked).deepEquals(['/api/v1/models/base']);
  });

  test('a list the server refuses fails and is not empty', () async {
    for (final status in [401, 403]) {
      await check(offered(_OpenWebUi(admin: false)..status = status))
          .throws<DioException>();
    }
  });
}
