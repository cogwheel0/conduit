@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/models/server_config.dart';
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
}
