import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(id: 's', name: 'S', url: 'http://localhost:0');

/// The tools the chat offers, which are stored on the device.
final class _ChatTools extends ToolsList {
  final deleted = <String>[];

  @override
  Future<List<Tool>> build() async => const [];

  @override
  Future<void> removeDeleted(String id) async => deleted.add(id);
}

/// An Open WebUI with the same two items in each list.
final class _Workspace implements HttpClientAdapter {
  List<String> ids = ['tides', 'winds'];
  bool refuses = false;
  int deletes = 0;

  /// Holds the answer to a delete, or the list that is asked for next.
  Completer<void>? holdDelete;
  Completer<void>? holdList;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    if (path.endsWith('/delete')) {
      deletes++;
      await holdDelete?.future;
      if (refuses) return _json({'detail': 'Not yours'}, 403);
      ids = [...ids]..remove('tides');
      return _json(true);
    }
    final query = options.uri.queryParameters['query'] ?? '';
    final items = [
      for (final id in ids)
        if (id.contains(query))
        {'id': id, 'name': id, 'command': id, 'user_id': 'ada'},
    ];
    final held = holdList;
    holdList = null;
    await held?.future;
    return _json(
      path.contains('/tools') ? items : {'items': items, 'total': items.length},
    );
  }

  ResponseBody _json(Object? body, [int status = 200]) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Workspace server;
  late ProviderContainer container;

  setUp(() async {
    server = _Workspace();
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
    )..dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    api.dio.interceptors.clear();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => _server),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        authTokenProvider3.overrideWithValue('token'),
        toolsListProvider.overrideWith(_ChatTools.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
  });

  final lists =
      <
        String,
        ({
          Future<void> Function() read,
          WorkspaceCollectionState<Object?> Function() shown,
          Future<void> Function() refresh,
          Future<void> Function() delete,
          Future<void> Function(String query) search,
        })
      >{
        'models': (
          read: () => container.read(workspaceModelsProvider.future),
          shown: () => container.read(workspaceModelsProvider).requireValue,
          refresh: () =>
              container.read(workspaceModelsProvider.notifier).refresh(),
          delete: () =>
              container.read(workspaceModelsProvider.notifier).delete('tides'),
          search: (query) =>
              container.read(workspaceModelsProvider.notifier).setQuery(query),
        ),
        'knowledge': (
          read: () => container.read(workspaceKnowledgeProvider.future),
          shown: () => container.read(workspaceKnowledgeProvider).requireValue,
          refresh: () =>
              container.read(workspaceKnowledgeProvider.notifier).refresh(),
          delete: () => container
              .read(workspaceKnowledgeProvider.notifier)
              .delete('tides'),
          search: (query) =>
              container.read(workspaceKnowledgeProvider.notifier).setQuery(query),
        ),
        'prompts': (
          read: () => container.read(workspacePromptsProvider.future),
          shown: () => container.read(workspacePromptsProvider).requireValue,
          refresh: () =>
              container.read(workspacePromptsProvider.notifier).refresh(),
          delete: () =>
              container.read(workspacePromptsProvider.notifier).delete('tides'),
          search: (query) =>
              container.read(workspacePromptsProvider.notifier).setQuery(query),
        ),
        'tools': (
          read: () => container.read(workspaceToolsProvider.future),
          shown: () => container.read(workspaceToolsProvider).requireValue,
          refresh: () =>
              container.read(workspaceToolsProvider.notifier).refresh(),
          delete: () =>
              container.read(workspaceToolsProvider.notifier).delete('tides'),
          search: (query) =>
              container.read(workspaceToolsProvider.notifier).setQuery(query),
        ),
        'skills': (
          read: () => container.read(workspaceSkillsProvider.future),
          shown: () => container.read(workspaceSkillsProvider).requireValue,
          refresh: () =>
              container.read(workspaceSkillsProvider.notifier).refresh(),
          delete: () =>
              container.read(workspaceSkillsProvider.notifier).delete('tides'),
          search: (query) =>
              container.read(workspaceSkillsProvider.notifier).setQuery(query),
        ),
      };

  for (final MapEntry(key: name, value: list) in lists.entries) {
    test('an item deleted from $name is gone at once, also over a read from '
        'before it, and back in its place where that is refused', () async {
      (String, int) shown() {
        final now = list.shown();
        final ids = [
          for (final item in now.items) (item as dynamic).id as String,
        ];
        return (ids.join(' '), now.total);
      }

      await list.read();
      check(shown()).equals(('tides winds', 2));

      server.refuses = true;
      final refused = check(list.delete()).throws<DioException>();
      check(shown()).equals(('winds', 1));
      await refused;
      check(shown()).equals(('tides winds', 2));

      server.refuses = false;
      final heldList = server.holdList = Completer<void>();
      final heldDelete = server.holdDelete = Completer<void>();
      final reading = list.refresh();
      await pumpEventQueue();
      final gone = list.delete();
      final again = list.delete();
      check(shown()).equals(('winds', 1));
      heldList.complete();
      await reading;
      check(shown()).equals(('winds', 1));
      heldDelete.complete();
      await gone;
      await again;
      check((shown(), server.deletes)).equals((('winds', 1), 2));
    });

    test('an item whose delete from $name is refused stays out of another search',
        () async {
      await list.read();
      server.refuses = true;
      final held = server.holdDelete = Completer<void>();
      final refused = check(list.delete()).throws<DioException>();
      await list.search('winds');
      held.complete();
      await refused;
      await pumpEventQueue();
      (String, int) shown() {
        final now = list.shown();
        final ids = [
          for (final item in now.items) (item as dynamic).id as String,
        ];
        return (ids.join(' '), now.total);
      }

      check(shown()).equals(('winds', 1));
      await list.search('');
      check(shown()).equals(('tides winds', 2));
    });
  }
}
