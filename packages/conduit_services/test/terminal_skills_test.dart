@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An Open WebUI server with two machines, each with a skill of its own.
final class _Web implements HttpClientAdapter {
  _Web(this.own);

  /// A terminal of the person's own, by its address.
  final String own;
  final asked = <RequestOptions>[];

  /// The machine skills were asked of, and for which chat.
  List<(String, Object?)> get machines => [
    for (final it in asked)
      if (it.uri.pathSegments case [_, _, 'terminals', final id, 'skills'])
        (id, it.headers['X-Session-Id']),
  ];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options);
    final Object body = switch (options.uri.path) {
      '/api/v1/skills/list' => {
        'items': [
          {'id': 'tide-tables', 'name': 'Tide Tables', 'user_id': 'u'},
        ],
        'total': 1,
      },
      '/api/v1/terminals/' => [
        {'id': 'quay', 'name': 'Quay'},
        {'id': 'loom', 'name': 'Loom room'},
        {
          'id': 'kiln',
          'name': 'Kiln',
          'contexts': {
            'chat': {'context_id': 'chat_id'},
          },
        },
      ],
      // One of the person's own, switched on in the settings.
      '/api/v1/users/user/settings' => {
        'ui': {
          'terminalServers': [
            {
              'url': own,
              'name': 'Own shell',
              'key': 'k',
              'enabled': true,
              'config': {'enable': true},
            },
          ],
        },
      },
      '/api/v1/folders/yard' => {
        'id': 'yard',
        'name': 'Yard',
        'data': {'terminal_id': 'kiln'},
      },
      '/api/v1/terminals/kiln/skills' => [
        {'id': 'terminal:fire', 'name': 'Fire'},
      ],
      '/api/v1/folders/shed' => {
        'id': 'shed',
        'name': 'Shed',
        'data': {'terminal_id': 'loom'},
      },
      '/api/v1/folders/attic' => {
        'id': 'attic',
        'name': 'Attic',
        'data': {'terminal_id': 'gone'},
      },
      '/api/v1/terminals/quay/skills' => [
        {'id': 'terminal:chart', 'name': 'Chart'},
      ],
      '/api/v1/terminals/loom/skills' => [
        {'id': 'terminal:weave', 'name': 'Weave'},
      ],
      _ => const <String, Object?>{},
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _NoFolders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

final class _Quay extends SelectedTerminalId {
  @override
  String? build() => 'quay';
}

void main() {
  late _Web web;
  late ComposerService composer;
  late List<String> askedOwn;

  setUp(() async {
    askedOwn = [];
    final own = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => own.close(force: true));
    own.listen((request) {
      askedOwn.add(request.uri.path);
      request.response
        ..headers.contentType = ContentType.json
        ..write('[{"id":"terminal:own","name":"Own"}]')
        ..close();
    });
    web = _Web('http://127.0.0.1:${own.port}');
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Home',
        url: 'https://harbour.example',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    api.dio.httpClientAdapter = web;
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        foldersProvider.overrideWith(_NoFolders.new),
        selectedTerminalIdProvider.overrideWith(_Quay.new),
        terminalSkillsSupportedProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
    composer = ComposerService(
      container,
      readChat: (id) async => Conversation(
        id: id,
        title: 'Tides',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        folderId: switch (id) {
          'in-shed' => 'shed',
          'in-yard' => 'yard',
          _ => null,
        },
      ),
    );
  });

  test('a search that names no chat lists the server\'s alone', () async {
    final found = await composer.skills('');
    check(
      found.items,
    ).deepEquals(const [SkillSummary(id: 'tide-tables', name: 'Tide Tables')]);
    check(web.machines).isEmpty();
  });

  const chart = SkillSummary(
    id: 'terminal:chart',
    name: 'Chart',
    onTerminal: true,
  );
  const weave = SkillSummary(
    id: 'terminal:weave',
    name: 'Weave',
    onTerminal: true,
  );
  const fire = SkillSummary(
    id: 'terminal:fire',
    name: 'Fire',
    onTerminal: true,
  );
  for (final (what, chat, skill, machine)
      in <(String, ComposerOptionsQuery, SkillSummary?, (String, Object?)?)>[
        (
          'a new chat: the account\'s terminal',
          const ComposerOptionsQuery(),
          chart,
          ('quay', null),
        ),
        (
          'a saved chat: the same, in the chat\'s own session',
          const ComposerOptionsQuery(chatId: 'chat-1'),
          chart,
          ('quay', 'chat-1'),
        ),
        (
          'a new chat in a folder with a machine: that one',
          const ComposerOptionsQuery(folderId: 'shed'),
          weave,
          ('loom', null),
        ),
        (
          'a saved chat in such a folder: that one',
          const ComposerOptionsQuery(chatId: 'in-shed'),
          weave,
          ('loom', 'in-shed'),
        ),
        (
          'a folder whose machine the account can\'t use: none',
          const ComposerOptionsQuery(folderId: 'attic'),
          null,
          null,
        ),
        (
          'a saved chat in a folder with a machine made for each chat: that one',
          const ComposerOptionsQuery(chatId: 'in-yard'),
          fire,
          ('kiln', 'in-yard'),
        ),
        (
          'a coding agent whose machine is gone: none, nor another',
          const ComposerOptionsQuery(modelId: 'agent:gone:claude-code:tide'),
          null,
          null,
        ),
        (
          'a coding agent: the machine it is on',
          const ComposerOptionsQuery(modelId: 'agent:loom:claude-code:tide'),
          weave,
          ('loom', null),
        ),
      ]) {
    test('the skills on the terminal of $what', () async {
      final found = await composer.skills('', onTerminalOf: chat);
      check(found.items).deepEquals([?skill]);
      check(web.machines).deepEquals([?machine]);
      check(askedOwn).isEmpty();
      // The server's own are another search's.
      check(web.asked.where((it) => it.uri.path == '/api/v1/skills/list'))
          .isEmpty();
    });
  }
}
