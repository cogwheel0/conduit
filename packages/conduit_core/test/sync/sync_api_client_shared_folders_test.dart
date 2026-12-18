import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Issue #710: folders another user shared with this account come from
/// `GET /api/v1/folders/shared`, a separate route from the owned-folders list.
/// The pull seam must merge both so shared folders reach the folders table.
void main() {
  group('ApiSyncApiClient.getFoldersRaw shared folders', () {
    test('merges shared folders after owned ones tagged shared:true', () async {
      final client = _buildClient(
        _RouteAdapter({
          '/api/v1/folders/': (200, [_owned('a')]),
          '/api/v1/folders/shared': (
            200,
            [
              _shared('b', owner: 'Alex', permission: 'read'),
              // Owner listing wins on an id collision.
              _shared('a', owner: 'Someone', permission: 'write'),
            ],
          ),
        }),
      );

      final (folders, enabled) = await client.getFoldersRaw();

      check(enabled).isTrue();
      check(folders.map((f) => f['id'])).deepEquals(['a', 'b']);
      check(folders[0]).not((it) => it.containsKey('shared'));
      check(folders[1]['shared']).equals(true);
      check(folders[1]['owner_name']).equals('Alex');
      check(folders[1]['permission']).equals('read');
    });

    test('a server without the shared route (404) yields owned only', () async {
      final client = _buildClient(
        _RouteAdapter({
          '/api/v1/folders/': (200, [_owned('a')]),
          '/api/v1/folders/shared': (404, {'detail': 'Not Found'}),
        }),
      );

      final (folders, enabled) = await client.getFoldersRaw();

      check(enabled).isTrue();
      check(folders.map((f) => f['id'])).deepEquals(['a']);
    });

    test(
      'a transient shared-route failure throws (no partial replace)',
      () async {
        // The pull replaces the folders table from this list, so an owned-only
        // result would purge cached shared folders until the next good pull.
        final client = _buildClient(
          _RouteAdapter({
            '/api/v1/folders/': (200, [_owned('a')]),
            '/api/v1/folders/shared': (500, {'detail': 'boom'}),
          }),
        );

        await check(client.getFoldersRaw()).throws<DioException>();
      },
    );

    // Open WebUI 0.14.1 removed `/folders/shared` and lists the folders
    // shared with the account among its own, each with `owner_name` (on a
    // folder shared with or by the account) and `write_access`.
    test('a list with write access marks the folders of others shared, with '
        'their access, and asks no shared route', () async {
      final adapter = _RouteAdapter({
        '/api/v1/folders/': (
          200,
          [
            {..._owned('a'), 'user_id': 'me', 'write_access': true},
            // Shared by this account: still its own.
            {
              ..._owned('s'),
              'user_id': 'me',
              'owner_name': 'Ada',
              'write_access': true,
            },
            {
              ..._owned('b'),
              'user_id': 'other-user',
              'owner_name': 'Alex',
              'write_access': false,
            },
            {
              ..._owned('c'),
              'user_id': 'other-user',
              'owner_name': 'Alex',
              'write_access': true,
            },
          ],
        ),
        '/api/v1/auths/': (200, _me),
      });
      final client = _buildClient(adapter);

      final (folders, enabled) = await client.getFoldersRaw();

      check(enabled).isTrue();
      check(folders.map((f) => f['id'])).deepEquals(['a', 's', 'b', 'c']);
      check(folders[0]).not((it) => it.containsKey('shared'));
      check(folders[1]).not((it) => it.containsKey('shared'));
      check(folders[2]['shared']).equals(true);
      check(folders[2]['owner_name']).equals('Alex');
      check(folders[2]['permission']).equals('read');
      check(folders[3]['shared']).equals(true);
      check(folders[3]['permission']).equals('write');
      check(adapter.paths).not((it) => it.contains('/api/v1/folders/shared'));
    });

    test('a list with write access whose account cannot be read throws (no '
        'partial replace)', () async {
      final client = _buildClient(
        _RouteAdapter({
          '/api/v1/folders/': (
            200,
            [
              {..._owned('b'), 'user_id': 'other-user', 'write_access': false},
            ],
          ),
          '/api/v1/auths/': (500, {'detail': 'boom'}),
        }),
      );

      await check(client.getFoldersRaw()).throws<Object>();
    });

    test('feature disabled (403 on owned) short-circuits', () async {
      final adapter = _RouteAdapter({
        '/api/v1/folders/': (403, {'detail': 'disabled'}),
        '/api/v1/folders/shared': (200, [_shared('b')]),
      });
      final client = _buildClient(adapter);

      final (folders, enabled) = await client.getFoldersRaw();

      check(enabled).isFalse();
      check(folders).isEmpty();
      check(adapter.paths).deepEquals(['/api/v1/folders/']);
    });
  });
}

const _me = <String, dynamic>{
  'id': 'me',
  'email': 'ada@example.com',
  'name': 'Ada',
  'role': 'user',
};

Map<String, dynamic> _owned(String id) => {
  'id': id,
  'name': 'F$id',
  'parent_id': null,
  'created_at': 50,
  'updated_at': 100,
};

Map<String, dynamic> _shared(
  String id, {
  String owner = 'Owner',
  String permission = 'read',
}) => {
  ..._owned(id),
  'user_id': 'other-user',
  'owner_name': owner,
  'permission': permission,
};

class _RouteAdapter implements HttpClientAdapter {
  _RouteAdapter(this.routes);

  final Map<String, (int, Object?)> routes;
  final List<String> paths = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add(options.path);
    final (status, body) = routes[options.path] ?? (404, null);
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(jsonEncode(body)))),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

SyncApiClient _buildClient(HttpClientAdapter adapter) {
  final service = ApiService(
    serverConfig: const ServerConfig(
      id: 'test',
      name: 'Test',
      url: 'http://localhost:0',
    ),
    workerManager: WorkerManager(),
  );
  service.dio.httpClientAdapter = adapter;
  service.dio.interceptors.clear();
  return ApiSyncApiClient(service, ownsDatabase: (_) => true);
}
