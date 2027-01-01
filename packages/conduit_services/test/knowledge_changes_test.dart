@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(id: 's', name: 'S', url: 'http://localhost:0');

/// A base with two files, whose server answers a change when the test says so.
final class _Base implements HttpClientAdapter {
  final files = {'f1': 'route.txt', 'f2': 'gear.md'};
  final held = <String, Completer<int>>{};

  /// The folders read, in turn.
  final read = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, Object>{};
    var status = 200;
    if (options.path.endsWith('/files/pending')) {
      body = const <Object>[];
    } else if (options.path.endsWith('/files')) {
      read.add('${options.queryParameters['directory_id']}');
      body = {
        'total': files.length,
        'items': [
          for (final MapEntry(:key, :value) in files.entries)
            {'id': key, 'filename': value},
        ],
      };
    } else if (options.path.endsWith('/file/remove')) {
      final id = '${(options.data as Map)['file_id']}';
      status = await (held[id] = Completer<int>()).future;
      if (status == 200) files.remove(id);
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<WorkspaceService> _open(_Base base) async {
  final api = ApiService(serverConfig: _server, workerManager: WorkerManager())
    ..dio.httpClientAdapter = base;
  api.dio.interceptors.clear();
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      apiServiceProvider.overrideWithValue(api),
      activeServerProvider.overrideWith((ref) async => _server),
      currentUserProvider2.overrideWithValue(
        const User(id: 'ada', username: 'a', email: 'a@e.com', role: 'user'),
      ),
      authTokenProvider3.overrideWithValue('token'),
    ],
  );
  addTearDown(container.dispose);
  await container.read(activeServerProvider.future);
  return WorkspaceService(container);
}

void main() {
  test(
    'an answer about one file is without what still waits for another',
    () async {
      final base = _Base();
      final workspace = await _open(base);
      List<String> names(WorkspaceFiles files) => [
        for (final file in files.files) file.filename,
      ];
      const query = WorkspaceFilesQuery(knowledgeId: 'k1');
      check(names(await workspace.files(query)))
          .deepEquals(['route.txt', 'gear.md']);

      Future<WorkspaceFiles> remove(String id) => workspace.fileAction(
        WorkspaceFileAction(
          knowledgeId: 'k1',
          fileId: id,
          op: WorkspaceFileOp.remove,
        ),
      );
      final first = remove('f1');
      final second = remove('f2');
      await pumpEventQueue();
      check(names(await workspace.files(query)))
          .deepEquals(['route.txt', 'gear.md']);
      base.held['f1']!.complete(200);
      check(names(await first)).deepEquals(['gear.md']);
      final refused = check(second).throws<Object>();
      base.held['f2']!.complete(400);
      await refused;
      check(names(await workspace.files(query))).deepEquals(['gear.md']);
    },
  );

  test(
    'a folder renamed or deleted leaves the one opened since open',
    () async {
      final base = _Base();
      final workspace = await _open(base);
      await workspace.files(
        const WorkspaceFilesQuery(knowledgeId: 'k1', directoryId: 'd1'),
      );
      for (final op in [
        WorkspaceDirectoryOp.rename,
        WorkspaceDirectoryOp.delete,
      ]) {
        base.read.clear();
        final answer = await workspace.directoryAction(
          WorkspaceDirectoryAction(
            knowledgeId: 'k1',
            op: op,
            directoryId: 'd2',
            name: 'Walks',
          ),
        );
        check(answer.directoryId).equals('d1');
        check(base.read).deepEquals(['d1']);
      }
    },
  );

  test('the folder open is deleted from the one it was in', () async {
    final base = _Base();
    final workspace = await _open(base);
    await workspace.files(
      const WorkspaceFilesQuery(knowledgeId: 'k1', directoryId: 'd1'),
    );
    final answer = await workspace.directoryAction(
      const WorkspaceDirectoryAction(
        knowledgeId: 'k1',
        op: WorkspaceDirectoryOp.delete,
        directoryId: 'd1',
        parentId: 'd0',
        name: '',
      ),
    );
    check(answer.directoryId).equals('d0');
  });
}
