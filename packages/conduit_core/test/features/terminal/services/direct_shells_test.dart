@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell_list.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Open Terminal as everybody with its key reaches it: it can't tell who began
/// which shell.
final class _OpenTerminal {
  _OpenTerminal(this._http) {
    _http.listen((request) => unawaited(_answer(request)));
  }

  static Future<_OpenTerminal> start() async =>
      _OpenTerminal(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _http;

  /// Each with its id, when it began and its session.
  final shells = <({String id, String at, String scope})>[];
  bool listsEverySession = true;

  TerminalServerInfo get info => TerminalServerInfo(
    kind: TerminalServerKind.direct,
    selectionId: 'http://127.0.0.1:${_http.port}',
    baseUrl: Uri.parse('http://127.0.0.1:${_http.port}'),
    apiKey: 'shared-key',
  );

  void begin(String id, {String second = '01', String scope = 'chat-1'}) =>
      shells.add((id: id, at: '2026-12-25T09:00:$second.000001Z', scope: scope));

  Future<void> close() => _http.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    final scope = request.headers.value('x-session-id') ?? '';
    final path = request.uri.pathSegments;
    Map<String, Object?> told(({String id, String at, String scope}) shell) => {
      'id': shell.id,
      'created_at': shell.at,
    };
    Object? body;
    switch ((request.method, path)) {
      case ('POST', ['api', 'terminals']):
        begin('made-${shells.length}', second: '${10 + shells.length}', scope: scope);
        body = told(shells.last);
      case ('GET', ['api', 'terminals']):
        body = [
          for (final shell in shells)
            if (shell.scope == scope) told(shell),
        ];
      case ('GET', ['sessions']) when listsEverySession:
        body = [
          for (final shell in shells)
            {
              ...told(shell),
              'kind': 'shell',
              'chat_id': shell.scope,
              'command': 'vim',
            },
        ];
      case ('DELETE', [..., final id]):
        shells.removeWhere((shell) => shell.id == id);
        body = {};
      default:
        request.response.statusCode = HttpStatus.notFound;
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

void main() {
  late _OpenTerminal box;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    box = await _OpenTerminal.start();
    addTearDown(box.close);
  });

  /// As the app makes it for account [id], with each start anew.
  TerminalService app([String id = 'home']) {
    final api = ApiService(
      serverConfig: ServerConfig(
        id: id,
        name: 'Home server',
        url: 'https://chat.example',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    addTearDown(api.dispose);
    return TerminalService(api);
  }

  Future<List<List<String>>> listed(TerminalService service) async {
    final (own, others) = await service.runningShellsByPage(
      box.info,
      sessionScopeId: 'chat-1',
    );
    return [
      [for (final shell in own) shell.id],
      [for (final shell in others) shell.id],
    ];
  }

  test('a direct terminal\'s list has the shells this account began here, '
      'also after a restart, and nobody else\'s', () async {
    final service = app();
    box.begin('theirs');
    await service.createSession(box.info, sessionScopeId: 'chat-1');
    await service.createSession(box.info, sessionScopeId: 'chat-2');
    box.begin('theirs-too', scope: 'chat-2');

    for (final app in [service, app()]) {
      check(await listed(app)).deepEquals([
        ['made-1'],
        ['made-2'],
      ]);
    }
    // Nor can one of theirs be joined or ended by its id.
    for (final (id, scope) in [
      ('made-1', 'chat-1'),
      ('made-2', 'chat-2'),
      ('theirs', null),
      ('theirs-too', null),
    ]) {
      check(
        because: id,
        await service.scopeOfShell(box.info, id, sessionScopeId: 'chat-1'),
      ).equals(scope);
    }
    check(await listed(app('other'))).deepEquals([[], []]);
  });

  test('a shell of the terminal page is of no chat, and one of a temporary '
      'chat is of that', () async {
    final service = app();
    for (final scope in [terminalPageScopeId, 'local:draft']) {
      await service.createSession(box.info, sessionScopeId: scope);
    }
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final shells = await listTerminalShells(
      container.read,
      service,
      box.info,
      sessionScopeId: 'chat-1',
    );
    check({for (final it in shells) it.shell.chatId: it.origin}).deepEquals({
      terminalPageScopeId: TerminalShellOrigin.noChat,
      'local:draft': TerminalShellOrigin.temporaryChat,
    });
  });

  test('an id that comes again is another shell', () async {
    final service = app();
    await service.createSession(box.info, sessionScopeId: 'chat-1');
    box.shells.clear();
    box.begin('made-0', second: '59');
    check(await listed(service)).deepEquals([[], []]);
  });

  test('a server that lists one session only shows that one\'s', () async {
    final service = app();
    await service.createSession(box.info, sessionScopeId: 'chat-1');
    await service.createSession(box.info, sessionScopeId: 'chat-2');
    box.listsEverySession = false;
    check(await listed(service)).deepEquals([['made-0'], []]);
    // What it didn't say isn't forgotten.
    box.listsEverySession = true;
    check(await listed(service)).deepEquals([['made-0'], ['made-1']]);
  });

  test('what has ended is forgotten, the newest are kept, and signing out '
      'deletes them', () async {
    final service = app();
    Iterable<String> kept() => [
      for (final key in PreferencesStore.keys())
        if (key.startsWith('terminal_shells_begun'))
          PreferencesStore.getString(key)!,
    ];
    for (var i = 0; i < 52; i++) {
      await service.createSession(box.info, sessionScopeId: 'chat-1');
    }
    check((await listed(service)).first).length.equals(50);
    check(kept().single)
      ..not((it) => it.contains('shared-key'))
      ..not((it) => it.contains('127.0.0.1'));

    box.shells.removeWhere((shell) => shell.id != 'made-51');
    await listed(service);
    check(kept().single)
      ..contains('made-51')
      ..not((it) => it.contains('made-50'));

    await clearOpenWebUiAccountPreferences('home');
    check(kept()).isEmpty();

    // Asked for before the sign-out, and made after it.
    await service.createSession(box.info, sessionScopeId: 'chat-1');
    check(box.shells).length.equals(2);
    check(kept()).isEmpty();
  });
}
