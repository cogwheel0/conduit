import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_side_task.dart';
import 'package:conduit_core/features/hermes/models/hermes_slash_command.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

final class _Refusal implements Exception {
  const _Refusal(this.code, this.message);

  final int code;
  final String message;
}

/// A Desktop Gateway socket (the legacy wire, or a session authority's
/// when [authority]) that records every request and answers through
/// [handler], else with an empty object.
final class _Gateway {
  _Gateway({this.authority = false, this.contract = 8}) {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {'session_authority': authority},
            },
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      final id = frame['id'];
      final method = frame['method'];
      if (id == null || method is! String) return;
      final params = Map<String, dynamic>.from(
        (frame['params'] as Map?) ?? const {},
      );
      sent.add((method, params));
      Object? result;
      try {
        result = handler?.call(method, params) ?? _answer(method, params);
      } on _Refusal catch (refusal) {
        scheduleMicrotask(
          () => incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': refusal.code, 'message': refusal.message},
            }),
          ),
        );
        return;
      }
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
        ),
      );
    });
  }

  final bool authority;
  final int contract;
  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <(String, Map<String, dynamic>)>[];
  Object? Function(String method, Map<String, dynamic> params)? handler;

  Object? defaults(String method, Map<String, dynamic> params) =>
      _answer(method, params);

  Object? _answer(String method, Map<String, dynamic> params) {
    switch (method) {
      case 'session.resume':
        return {
          'session_id': 'rt-1',
          'stored_session_id': params['session_id'],
          'running': true,
          'info': {'desktop_contract': contract},
          if (authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
          },
        };
    }
    return const <String, Object?>{};
  }

  void event(String type, Map<String, Object?> payload) => incoming.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {'type': type, 'session_id': 'rt-1', 'payload': payload},
    }),
  );

  List<Map<String, dynamic>> calls(String method) => [
    for (final (name, params) in sent)
      if (name == method) params,
  ];
}

final class _Rest implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(
      options.uri.path == '/api/status'
          ? {'auth_required': false, 'gateway_running': true}
          : <String, Object?>{},
    ),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

HermesDesktopApiService _service(_Gateway gateway) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = _Rest(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => gateway.channel,
    ),
    gatewayStartRetryDelays: const [Duration.zero],
  );
  addTearDown(() async {
    service.close();
    await gateway.incoming.close();
  });
  return service;
}

/// A catalog in the shape Hermes 0.23.3 answers `commands.catalog` with.
const Map<String, Object?> _catalog = {
  'pairs': [
    ['/new', 'Start a new session (usage: /new [name])'],
    ['/clear', 'Clear screen and start a new session'],
    ['/btw', 'Ask a side question'],
    ['/bg', 'Run a prompt in a separate background session'],
    ['/model', 'Switch model'],
    ['/reasoning', 'Set reasoning effort'],
    ['/status', 'Show session status'],
    ['/skills', 'Manage skills'],
    ['/rollback', 'List or restore filesystem checkpoints'],
    ['/tide-tables', 'Reads tide tables'],
    ['/harbour-notice', 'Drafts a harbour notice'],
    ['/packing-list', 'Packs a bag'],
  ],
  // Aliases are only in `canon`, as Hermes 0.23.3 lists them.
  'canon': {'/reset': '/new', '/new': '/new', '/q': '/queue'},
  'commands': {
    '/new': {'argument_mode': 'text', 'desktop': null},
    '/reset': {'argument_mode': 'text', 'desktop': null},
    '/clear': {'argument_mode': null, 'desktop': 'terminal'},
    '/btw': {'argument_mode': 'text', 'desktop': null},
    '/bg': {'argument_mode': 'text', 'desktop': null},
    '/model': {'argument_mode': 'text', 'desktop': 'hidden'},
    '/reasoning': {'argument_mode': 'options', 'desktop': null},
    '/status': {'argument_mode': null, 'desktop': null},
    '/skills': {'argument_mode': 'options', 'desktop_subcommands': <String>[]},
    '/rollback': {'argument_mode': 'text', 'desktop': null},
  },
  'skills': {
    '/tide-tables': {'usage': 0, 'origin': 'bundled'},
    '/harbour-notice': {'usage': 4, 'origin': 'local'},
    '/packing-list': {'usage': 4, 'origin': 'hub'},
  },
};

void main() {
  setUpAll(() => registerFallbackValue(''));
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  group('the / menu', () {
    test('lists the commands the gateway offers remote clients, then the '
        'skills most used first', () {
      check(hermesSlashCommandsFromCatalog(_catalog)).deepEquals([
        const HermesSlashCommand(
          name: 'new',
          description: 'Start a new session (usage: /new [name])',
          action: HermesSlashAction.newChat,
          argumentMode: 'text',
          aliases: ['reset'],
        ),
        const HermesSlashCommand(
          name: 'btw',
          description: 'Ask a side question',
          action: HermesSlashAction.btw,
          argumentMode: 'text',
        ),
        const HermesSlashCommand(
          name: 'bg',
          description: 'Run a prompt in a separate background session',
          action: HermesSlashAction.background,
          argumentMode: 'text',
          aliases: ['background'],
        ),
        const HermesSlashCommand(
          name: 'status',
          description: 'Show session status',
        ),
        // Opens the chat's checkpoints.
        const HermesSlashCommand(
          name: 'rollback',
          description: 'List or restore filesystem checkpoints',
          action: HermesSlashAction.rollback,
          argumentMode: 'text',
        ),
        const HermesSlashCommand(
          name: 'harbour-notice',
          description: 'Drafts a harbour notice',
          skill: true,
        ),
        const HermesSlashCommand(
          name: 'packing-list',
          description: 'Packs a bag',
          skill: true,
        ),
        const HermesSlashCommand(
          name: 'tide-tables',
          description: 'Reads tide tables',
          skill: true,
        ),
      ]);
    });

    test('a gateway without command metadata keeps every row it lists', () {
      check(
        hermesSlashCommandsFromCatalog({
          'pairs': [
            ['/status', 'Show session status'],
            ['/packing-list', 'Packs a bag'],
          ],
        }).map((command) => command.name),
      ).deepEquals(['status', 'packing-list']);
    });

    test('is read from the gateway catalog', () async {
      final gateway = _Gateway()
        ..handler = (method, _) =>
            method == 'commands.catalog' ? _catalog : null;
      final commands = await _service(gateway).slashCommands();
      check(commands.map((c) => c.name)).deepEquals([
        'new',
        'btw',
        'bg',
        'status',
        'rollback',
        'harbour-notice',
        'packing-list',
        'tide-tables',
      ]);
    });
  });

  group('completions', () {
    test("complete a command's words in the chat's session", () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'complete.slash'
            ? {
                'items': [
                  {'text': 'list', 'display': 'list', 'meta': 'Checkpoints'},
                ],
                'replace_from': 10,
              }
            : null;
      final result = await _service(gateway)
          .completeSlash('/rollback ', storedId: 'stored-1');
      check(result.items).deepEquals([
        const HermesCompletion(
          text: 'list',
          display: 'list',
          meta: 'Checkpoints',
        ),
      ]);
      check(result.replaceFrom).equals(10);
      check(gateway.calls('complete.slash').single).deepEquals({
        'profile': 'default',
        'text': '/rollback ',
        'session_id': 'rt-1',
      });
    });

    test("complete an @ word against the chat's session", () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'complete.path'
            ? {
                'items': [
                  {'text': '@file:src/main.py', 'display': 'main.py'},
                  {
                    'text': '@folder:src/models/',
                    'display': 'models/',
                    'meta': 'dir',
                  },
                ],
              }
            : null;
      final result = await _service(gateway)
          .completePath('@file:src/m', storedId: 'stored-1');
      check(result.items.map((item) => item.text))
          .deepEquals(['@file:src/main.py', '@folder:src/models/']);
      check(gateway.calls('complete.path').single).deepEquals({
        'profile': 'default',
        'word': '@file:src/m',
        'session_id': 'rt-1',
      });
    });

    test('for a new chat ask without a session', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'complete.path'
            ? {
                'items': [
                  {'text': '@diff', 'display': '@diff', 'meta': 'git diff'},
                ],
              }
            : null;
      final result = await _service(gateway).completePath('@');
      check(result.items.single.text).equals('@diff');
      check(gateway.calls('complete.path').single)
          .deepEquals({'profile': 'default', 'word': '@'});
      check(gateway.calls('session.resume')).isEmpty();
    });
  });

  group('side questions and background runs', () {
    test('an answer that comes before the task id is kept', () async {
      final gateway = _Gateway();
      final service = _service(gateway);
      gateway.handler = (method, _) {
        if (method != 'prompt.btw') return null;
        // Hermes starts the side agent before it answers with the id.
        gateway.event('btw.complete', {
          'task_id': 'btw_1a2b3c',
          'text': 'Day one, in the afternoon.',
        });
        return {'task_id': 'btw_1a2b3c'};
      };
      final task = await service.askAside(
        'stored-1',
        HermesSideTaskKind.btw,
        'Which day had the museum?',
      );
      await pumpEventQueue();
      check(service.sideTasksFor('stored-1').single)
          .equals(task.answered('Day one, in the afternoon.'));
    });

    test('a twenty-first running task is refused before it is asked, two '
        'asked at once take one place, and none running is dropped', () async {
      var next = 0;
      var refuse = false;
      final gateway = _Gateway()
        ..handler = (method, _) {
          if (method != 'prompt.btw') return null;
          if (refuse) throw const _Refusal(4002, 'busy');
          return {'task_id': 'btw_${next++}'};
        };
      final service = _service(gateway);
      for (var i = 0; i < 19; i++) {
        await service.askAside('stored-1', HermesSideTaskKind.btw, 'Q$i');
      }
      // Two asked at once take the one place left, not two.
      final first = service.askAside('stored-1', HermesSideTaskKind.btw, 'A');
      final second = service.askAside('stored-1', HermesSideTaskKind.btw, 'B');
      await check(second).throws<StateError>();
      await first;
      check(gateway.calls('prompt.btw')).length.equals(20);
      // With twenty running, another is refused before it is asked.
      await check(
        service.askAside('stored-1', HermesSideTaskKind.btw, 'C'),
      ).throws<StateError>();
      check(gateway.calls('prompt.btw')).length.equals(20);
      check(service.sideTasksFor('stored-1')).length.equals(20);
      // Once one is answered there is a place: an ask the gateway refuses
      // leaves it free, the next goes, and the answered one makes room.
      final answered = service.sideTaskChanges.first;
      gateway.event('btw.complete', {'task_id': 'btw_0', 'text': 'A0'});
      await answered;
      refuse = true;
      await check(
        service.askAside('stored-1', HermesSideTaskKind.btw, 'D'),
      ).throws<Object>();
      refuse = false;
      await service.askAside('stored-1', HermesSideTaskKind.btw, 'E');
      final tasks = service.sideTasksFor('stored-1');
      check(tasks).length.equals(20);
      check(tasks.every((t) => t.running)).isTrue();
    });

    test('an answer too long to keep whole is kept cut, not blank', () async {
      final gateway = _Gateway()
        ..handler = (method, _) =>
            method == 'prompt.background' ? {'task_id': 'bg_1'} : null;
      final service = _service(gateway);
      await service.askAside(
        'stored-1',
        HermesSideTaskKind.background,
        'Summarize the tide tables',
      );
      final answered = service.sideTaskChanges.first;
      gateway.event('background.complete', {
        'task_id': 'bg_1',
        'text': 'tide ' * 50000,
      });
      await answered;
      final task = service.sideTasksFor('stored-1').single;
      check(task.running).isFalse();
      check(task.text!).startsWith('tide tide');
      check(task.text!.length).isLessOrEqual(200001);
    });

    test('a side question is asked of the chat and its answer kept with '
        'it', () async {
      final gateway = _Gateway()
        ..handler = (method, _) =>
            method == 'prompt.btw' ? {'task_id': 'btw_1a2b3c'} : null;
      final service = _service(gateway);
      final changes = <String>[];
      service.sideTaskChanges.listen(changes.add);

      final task = await service.askAside(
        'stored-1',
        HermesSideTaskKind.btw,
        'Which day had the museum?',
      );
      check(task).equals(
        const HermesSideTask(
          id: 'btw_1a2b3c',
          kind: HermesSideTaskKind.btw,
          prompt: 'Which day had the museum?',
        ),
      );
      check(gateway.calls('prompt.btw').single).deepEquals({
        'profile': 'default',
        'session_id': 'rt-1',
        'text': 'Which day had the museum?',
      });
      check(service.sideTasksFor('stored-1')).deepEquals([task]);

      final answered = service.sideTaskChanges.first;
      gateway.event('btw.complete', {
        'task_id': 'btw_1a2b3c',
        'question': 'Which day had the museum?',
        'text': 'Day one, in the afternoon.',
      });
      check(await answered).equals('stored-1');
      check(service.sideTasksFor('stored-1'))
          .deepEquals([task.answered('Day one, in the afternoon.')]);
      check(service.sideTasksFor('stored-1').single.running).isFalse();
      check(changes).deepEquals(['stored-1', 'stored-1']);
    });

    test('a background run that failed says so, and a dismissed one '
        'goes', () async {
      final gateway = _Gateway()
        ..handler = (method, _) =>
            method == 'prompt.background' ? {'task_id': 'bg_4d5e6f'} : null;
      final service = _service(gateway);
      await service.askAside(
        'stored-1',
        HermesSideTaskKind.background,
        'List quiet beaches nearby',
      );
      final answered = service.sideTaskChanges.first;
      gateway.event('background.complete', {
        'task_id': 'bg_4d5e6f',
        'text': 'error: the model is unavailable',
      });
      await answered;
      final task = service.sideTasksFor('stored-1').single;
      check(task.failed).isTrue();
      check(task.text).equals('error: the model is unavailable');

      check(service.dismissSideTask('stored-1', 'bg_4d5e6f')).isTrue();
      check(service.sideTasksFor('stored-1')).isEmpty();
      check(service.dismissSideTask('stored-1', 'bg_4d5e6f')).isFalse();
    });

    test("another task's answer changes nothing", () async {
      final gateway = _Gateway()
        ..handler = (method, _) =>
            method == 'prompt.btw' ? {'task_id': 'btw_1a2b3c'} : null;
      final service = _service(gateway);
      final task = await service.askAside(
        'stored-1',
        HermesSideTaskKind.btw,
        'Which day had the museum?',
      );
      gateway.event('btw.complete', {
        'task_id': 'btw_999999',
        'text': 'Someone else asked.',
      });
      await pumpEventQueue();
      check(service.sideTasksFor('stored-1')).deepEquals([task]);
    });
  });

  group('approval mode', () {
    test('is read and set on the gateway', () async {
      final gateway = _Gateway()
        ..handler = (method, params) => switch (method) {
          'config.get' => {'value': 'smart'},
          'config.set' => {'value': params['value']},
          _ => null,
        };
      final service = _service(gateway);
      check(await service.approvalMode()).equals(HermesApprovalMode.smart);
      // Whether Hermes shows its thinking is read as a connection opens.
      final asked = gateway.calls('config.get');
      check(asked.where((params) => params['key'] != 'reasoning').single)
          .deepEquals({'profile': 'default', 'key': 'approvals.mode'});
      check(await service.setApprovalMode(HermesApprovalMode.off))
          .equals(HermesApprovalMode.off);
      check(gateway.calls('config.set').single).deepEquals({
        'profile': 'default',
        'key': 'approvals.mode',
        'value': 'off',
      });
    });

    test('is unavailable where the gateway refuses the read', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'config.get'
            ? throw const _Refusal(4002, 'unknown config key')
            : null;
      check(await _service(gateway).approvalMode()).isNull();
    });

    test('is not asked of a session authority', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway);
      await service.slashCommands();
      check(await service.approvalMode()).isNull();
      check(gateway.calls('config.get').map((params) => params['key']))
          .not((keys) => keys.contains('approvals.mode'));
    });
  });

  group('redirect', () {
    test('changes the running turn', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'session.redirect'
            ? {'status': 'redirected', 'text': 'Plan two days'}
            : null;
      final service = _service(gateway);
      check(await service.redirect('stored-1', 'Plan two days')).isTrue();
      check(gateway.calls('session.redirect').single).deepEquals({
        'profile': 'default',
        'session_id': 'rt-1',
        'text': 'Plan two days',
      });
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('sent once the turn ended becomes the next message', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => switch (method) {
          'session.redirect' => {'status': 'rejected'},
          'prompt.submit' => {'status': 'streaming'},
          _ => null,
        };
      final service = _service(gateway);
      check(await service.redirect('stored-1', 'Plan two days')).isFalse();
      check(gateway.calls('prompt.submit')).isNotEmpty();
    });

    test('is offered from desktop contract 4, and by a session '
        'authority', () async {
      Future<bool> offered(_Gateway gateway) async {
        final service = _service(gateway);
        await service.completePath('@', storedId: 'stored-1');
        return service.redirectAvailable;
      }

      check(await offered(_Gateway(contract: 3))).isFalse();
      check(await offered(_Gateway())).isTrue();
      check(await offered(_Gateway(authority: true))).isTrue();
    });
  });

  // An answer was checked against its chat only before and after the
  // service's waits; the check is read again just before each send.
  group('an answer whose chat goes while the session resumes', () {
    /// A session authority that lists [prompts], and a check that fails
    /// once the session has been resumed.
    (_Gateway, bool Function()) leaving({
      List<Map<String, Object?>> prompts = const [],
      bool authority = true,
    }) {
      var resumed = false;
      final gateway = _Gateway(authority: authority);
      gateway.handler = (method, params) {
        if (method != 'session.resume') return null;
        resumed = true;
        return {
          ...gateway.defaults(method, params) as Map<String, Object?>,
          'prompts': prompts,
        };
      };
      return (gateway, () => !resumed);
    }

    /// Every frame the service wrote to the socket.
    List<String> written(_Gateway gateway) => [
      for (final frame in verify(() => gateway.sink.add(captureAny())).captured)
        '$frame',
    ];

    test('a secret on a session authority sends no response', () async {
      final (gateway, stillValid) = leaving();
      final service = _service(gateway);

      await check(
        service.respondToDecision(
          runtimeId: 'rt-1',
          storedSessionId: 'stored-1',
          requestId: 'srq-s1',
          kind: HermesDecisionKind.secret,
          value: 'demo-secret-7f',
          stillValid: stillValid,
        ),
      ).throws<HermesDecisionAnswerWithdrawn>();
      check(written(gateway).where((f) => f.contains('demo-secret-7f')))
          .isEmpty();
    });

    test('a lone question a snapshot lists sends no clarify.respond',
        () async {
      final (gateway, stillValid) = leaving(
        prompts: [
          {
            'kind': 'clarify',
            'prompt_id': 'prompt-q',
            'execution_generation': 2,
            'question': 'Which tide?',
          },
        ],
      );
      final service = _service(gateway);

      await check(
        service.respondToDecision(
          runtimeId: 'rt-1',
          storedSessionId: 'stored-1',
          requestId: 'prompt-q',
          kind: HermesDecisionKind.clarification,
          value: 'Neap',
          stillValid: stillValid,
        ),
      ).throws<HermesDecisionAnswerWithdrawn>();
      check(gateway.calls('clarify.respond')).isEmpty();
    });

    test('a form on a session authority sends no response', () async {
      final (gateway, stillValid) = leaving();
      final service = _service(gateway);

      await check(
        service.respondToClarifyForm(
          runtimeId: 'rt-1',
          storedSessionId: 'stored-1',
          requestId: 'srq-f1',
          answers: const {'q0': 'Spring tide'},
          stillValid: stillValid,
        ),
      ).throws<HermesDecisionAnswerWithdrawn>();
      check(written(gateway).where((f) => f.contains('Spring tide')))
          .isEmpty();
    });

    test('an MCP set-up sends no connection.respond', () async {
      final (gateway, stillValid) = leaving(authority: false);
      final service = _service(gateway);

      await check(
        service.respondToDecision(
          runtimeId: 'rt-1',
          storedSessionId: 'stored-1',
          requestId: 'op-1/docs',
          kind: HermesDecisionKind.mcpSetup,
          value: 'approve',
          stillValid: stillValid,
        ),
      ).throws<HermesDecisionAnswerWithdrawn>();
      check(gateway.calls('connection.respond')).isEmpty();
    });
  });
}
