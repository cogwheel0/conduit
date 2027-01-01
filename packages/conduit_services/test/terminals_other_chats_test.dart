@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/gated_terminal_server.dart';

void main() {
  late GatedTerminalServer server;
  late AppDatabase database;
  late ProviderContainer container;

  setUp(() async {
    server = await GatedTerminalServer.start();
    addTearDown(server.close);
    final api = ApiService(
      serverConfig: ServerConfig(
        id: 'home',
        name: 'Home server',
        url: server.url,
        customHeaders: const {'X-Gate': 'open', 'Cookie': 'gate=pass'},
      ),
      workerManager: WorkerManager(),
      authToken: 'token-a',
    );
    addTearDown(api.dispose);
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        appDatabaseProvider.overrideWithValue(database),
        computerEnabledProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
  });

  test('the account\'s shells of other chats are listed with their chat, '
      'and one is shown on the page or ended', () async {
    await database
        .into(database.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'chat-1',
            title: 'Tide tables',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    server
      ..live = ['s-1']
      ..goneChats = {'chat-2'}
      ..elsewhere = {
        'chat-1': 'of-chat',
        'chat-2': 'of-gone',
        'chat-3': 'of-unknown',
        'temporary:a:b': 'of-temporary',
        'local:sidebar-terminal': 'of-page',
        'channel:c': 'of-channel',
      };
    final terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
    final box = await terminals.attach(
      const TerminalAttach(serverId: 'box', scopeId: 'chat-9'),
    );
    Future<List<Object?>> listed() async => [
      for (final s in (await terminals.shells(box.handle)).shells)
        (s.id, s.chatId, s.chatTitle, s.chatKind),
    ];
    check(await listed()).unorderedEquals([
      ('s-1', null, null, null),
      ('of-chat', 'chat-1', 'Tide tables', TerminalShellChat.saved),
      ('of-gone', 'chat-2', null, TerminalShellChat.deleted),
      ('of-unknown', 'chat-3', null, TerminalShellChat.saved),
      ('of-temporary', 'temporary:a:b', null, TerminalShellChat.temporary),
      ('of-page', 'local:sidebar-terminal', null, TerminalShellChat.none),
      ('of-channel', 'channel:c', null, TerminalShellChat.other),
    ]);
    // Only of those this device doesn't have.
    check(server.chatsAsked).unorderedEquals(['chat-2', 'chat-3']);

    // Joined as one of its own chat. Coming back by itself, the page has
    // its own again.
    for (final (chosen, last, joins, chat) in [
      ('of-temporary', null, 'of-temporary', 'temporary:a:b'),
      (null, 'of-temporary', 's-1', 'chat-9'),
    ]) {
      final window = StreamChannelController<dynamic>();
      final told = window.local.stream.firstWhere((m) => m is List<int>);
      unawaited(
        terminals.tunnel(
          box.handle,
          window.foreign,
          chosen: chosen,
          last: last,
        ),
      );
      await told;
      check(server.joined.last).equals((joins, true));
      check(server.joinedAs.last).equals(chat);
      await window.local.sink.close();
    }

    for (final id in ['of-gone', 's-1']) {
      await terminals.endShell(
        TerminalShellRef(handle: box.handle, shellId: id),
      );
    }
    check(server.ended).deepEquals(['elsewhere: of-gone', 's-1']);

    // A server that doesn't list them has the page's own.
    server
      ..sessions = false
      ..live = ['s-2'];
    check(await listed()).deepEquals([('s-2', null, null, null)]);
    await terminals.endShell(
      TerminalShellRef(handle: box.handle, shellId: 'of-chat'),
    );
    check(server.ended).length.equals(2);
  });

  test('of a direct terminal, whose key several people may use, a page has '
      'the shells begun here, and no others', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final asked = <String>[];
    final runs = {"somebody's": '2026-12-25T09:00:00.000001Z'};
    final machine = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => machine.close(force: true));
    machine.listen((request) async {
      final path = request.uri.pathSegments;
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        asked.add('join ${path.last}');
        final ws = await WebSocketTransformer.upgrade(request);
        ws.listen((_) {});
        ws
          ..add('{"type":"output","start":0,"end":3}')
          ..add(utf8.encode('now'));
        return;
      }
      final shells = [
        for (final MapEntry(key: id, value: at) in runs.entries)
          {'id': id, 'created_at': at, 'kind': 'shell', 'command': 'top'},
      ];
      Object? answer;
      switch ((request.method, path.first, path.last)) {
        case ('GET', _, 'config'):
          answer = {
            'features': {'terminal': true, 'events': true},
          };
        case ('GET', _, 'cwd'):
          answer = {'cwd': '/home/bench'};
        case ('GET', _, 'terminals' || 'sessions'):
          answer = shells;
        case ('POST', 'api', 'terminals'):
          asked.add('new');
          runs['mine'] = '2026-12-25T09:00:00.000002Z';
          answer = {'id': 'mine', 'created_at': runs['mine']};
        case ('DELETE', _, final id):
          asked.add('end $id');
          runs.remove(id);
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(answer ?? <String, Object>{}));
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${machine.port}';
    server.settings = {
      'ui': {
        'terminalServers': [
          {'url': url, 'key': 'shared', 'name': 'Bench', 'enabled': true},
        ],
      },
    };
    final terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
    final attached = await terminals.attach(TerminalAttach(serverId: url));
    check(attached.listsShells).isTrue();
    Future<List<String>> listed() async => [
      for (final shell in (await terminals.shells(attached.handle)).shells)
        '${shell.id} ${shell.program}',
    ];
    check(await listed()).isEmpty();
    for (var visit = 1; visit <= 2; visit++) {
      final window = StreamChannelController<dynamic>();
      final told = window.local.stream.firstWhere((m) => m is List<int>);
      unawaited(terminals.tunnel(attached.handle, window.foreign));
      await told;
      await window.local.sink.close();
    }
    check(asked).deepEquals(['new', 'join mine', 'join mine']);
    check(await listed()).deepEquals(['mine top']);
    check((await terminals.shells(attached.handle)).onlyBegunHere).isTrue();

    asked.clear();
    for (final id in ["somebody's", 'mine']) {
      await terminals.endShell(
        TerminalShellRef(handle: attached.handle, shellId: id),
      );
    }
    check(asked).deepEquals(['end mine']);
    check(await listed()).isEmpty();
  });
}
