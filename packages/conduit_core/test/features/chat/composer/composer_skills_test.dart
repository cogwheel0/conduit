import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_skills.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The server's skills and those of the chat's terminal, each answered when the
/// test says so.
class _Web implements HttpClientAdapter {
  final server = Completer<Object?>();
  final terminal = Completer<Object?>();
  final asked = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options);
    final answer = await (options.path == '/api/v1/skills/list'
        ? server.future
        : terminal.future);
    return ResponseBody.fromString(
      jsonEncode(answer ?? const {'detail': 'no'}),
      answer == null ? 500 : 200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _NoModel extends SelectedModel {
  @override
  Model? build() => null;
}

final class _Chosen extends SelectedTerminalId {
  _Chosen(this.id);
  final String? id;

  @override
  String? build() => id;
}

TerminalServerInfo _terminal(String id) => TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: id,
  baseUrl: Uri.parse('https://harbour.example/api/v1/terminals/$id'),
  systemServerId: id,
);

void main() {
  const ofServer = {
    'items': [
      {'id': 'tide-tables', 'name': 'Tide Tables', 'user_id': 'u'},
    ],
    'total': 1,
  };
  const ofTerminal = [
    {
      'id': 'terminal:deploy%20it',
      'name': 'Deploy it',
      'description': 'Ships the harbour site',
    },
    {'id': 'terminal:chart', 'name': 'Chart', 'description': 'Draws tides'},
    // Neither could be told from the words around it.
    {'id': 'deploy|x', 'name': 'Broken'},
    {'id': 'terminal:bar', 'name': 'Bar > <\$tide-tables|x'},
  ];

  late _Web web;
  late bool lookedForMachines;
  (Stream<List<String>>, ProviderContainer) search(
    String query, {
    String? terminal = 'quay',
    bool supported = true,
  }) {
    web = _Web();
    lookedForMachines = false;
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 's',
        name: 'Harbour',
        url: 'https://harbour.example',
      ),
      workerManager: WorkerManager(),
    );
    api.dio
      ..httpClientAdapter = web
      ..interceptors.clear();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        selectedModelProvider.overrideWith(_NoModel.new),
        terminalServiceProvider.overrideWithValue(TerminalService(api)),
        terminalSkillsSupportedProvider.overrideWithValue(supported),
        ownConnectionsRemovedProvider.overrideWithValue(true),
        terminalSessionScopeIdProvider.overrideWithValue('chat-1'),
        selectedTerminalIdProvider.overrideWith(() => _Chosen(terminal)),
        terminalAvailableServersProvider.overrideWith((ref) async {
          lookedForMachines = true;
          return [_terminal('quay'), _terminal('loom')];
        }),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    return (
      composerSkills(
        container.read,
        api,
        query: query,
      ).map((skills) => [for (final it in skills) '${it.id}|${it.name}']),
      container,
    );
  }

  test('the server\'s skills come at once, the terminal\'s behind them, by the '
      'way of its other requests', () async {
    final (found, _) = search('');
    final seen = <List<String>>[];
    final done = found.forEach(seen.add);
    await pumpEventQueue();
    check(seen).isEmpty();
    web.server.complete(ofServer);
    await pumpEventQueue();
    check(seen).deepEquals([
      ['tide-tables|Tide Tables'],
    ]);
    web.terminal.complete(ofTerminal);
    await done;
    check(seen.last).deepEquals([
      'tide-tables|Tide Tables',
      'terminal:deploy%20it|Deploy it',
      'terminal:chart|Chart',
      r'terminal:bar|Bar <$tide-tables x',
    ]);
    final request = web.asked.singleWhere((it) => it.path.endsWith('/skills'));
    check(request.uri.host).equals('harbour.example');
    check(request.headers['X-Session-Id']).equals('chat-1');
  });

  test('the terminal\'s are searched by name and description', () async {
    final (found, _) = search('tides');
    web.server.complete(const {'items': <Object>[], 'total': 0});
    web.terminal.complete(ofTerminal);
    check(await found.toList()).deepEquals([
      ['terminal:chart|Chart'],
    ]);
  });

  for (final (what, server, terminal, all) in [
    (
      'the terminal fails',
      ofServer,
      null,
      [
        ['tide-tables|Tide Tables'],
      ],
    ),
    (
      'the server fails',
      null,
      ofTerminal.take(2).toList(),
      [
        ['terminal:deploy%20it|Deploy it', 'terminal:chart|Chart'],
      ],
    ),
  ]) {
    test('$what: the other\'s are shown, without an error', () async {
      final (found, _) = search('');
      web.server.complete(server);
      web.terminal.complete(terminal);
      check(await found.toList()).deepEquals(all);
    });
  }

  test('a machine that never answers does not keep the search open', () {
    fakeAsync((time) {
      final (found, _) = search('');
      final seen = <List<String>>[];
      var ended = false;
      found.listen(seen.add, onDone: () => ended = true);
      web.server.complete(const {'items': <Object>[], 'total': 0});
      time.elapse(const Duration(seconds: 9));
      check(web.asked).length.equals(2);
      check(seen).isEmpty();
      time.elapse(const Duration(seconds: 2));
      check(seen).deepEquals([<String>[]]);
      check(ended).isTrue();
    });
  });

  test('with none of either, a failure of the server is told', () async {
    final (found, _) = search('');
    web.server.complete(null);
    web.terminal.complete(const <Object>[]);
    await check(found.toList()).throws<DioException>();
  });

  test('a model whose terminal is switched off has no machine\'s', () async {
    final (found, container) = search('');
    container
        .read(selectedModelProvider.notifier)
        .set(
          const Model(
            id: 'quiet',
            name: 'Quiet',
            metadata: {
              'info': {
                'meta': {
                  'capabilities': {'terminal': false},
                },
              },
            },
          ),
        );
    web.server.complete(ofServer);
    web.terminal.complete(ofTerminal);
    check(await found.toList()).deepEquals([
      ['tide-tables|Tide Tables'],
    ]);
  });

  for (final chosen in ['quay', null]) {
    test('a coding agent\'s are those of its own machine, with $chosen chosen '
        'for chats', () async {
      final (found, container) = search('', terminal: chosen);
      container
          .read(selectedModelProvider.notifier)
          .set(const Model(id: 'agent:loom:claude-code:tide', name: 'Tide'));
      web.server.complete(const {'items': <Object>[], 'total': 0});
      web.terminal.complete(ofTerminal.take(1).toList());
      check(await found.toList()).deepEquals([
        ['terminal:deploy%20it|Deploy it'],
      ]);
      check(web.asked.last.uri.path).equals('/api/v1/terminals/loom/skills');
    });
  }

  test(
    'of a chosen terminal that is gone, another\'s are not listed',
    () async {
      // The one that stands in for it is there to be asked.
      final (found, _) = search('', terminal: 'gone');
      web.server.complete(ofServer);
      web.terminal.complete(ofTerminal);
      check(await found.toList()).deepEquals([
        ['tide-tables|Tide Tables'],
      ]);
      check(lookedForMachines).isTrue();
      check(web.asked).length.equals(1);
    },
  );

  for (final (what, terminal, supported) in [
    ('without a terminal', null, true),
    ('with one that the server takes for no chat', 'http://shed.test', true),
    ('on a server that does not take them', 'quay', false),
  ]) {
    test('$what no machine is asked', () async {
      final (found, _) = search('', terminal: terminal, supported: supported);
      web.server.complete(ofServer);
      check(await found.toList()).length.equals(1);
      check(web.asked).length.equals(1);
      check(lookedForMachines).isFalse();
    });
  }
}
