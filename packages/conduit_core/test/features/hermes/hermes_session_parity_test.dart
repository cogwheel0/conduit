import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart';
import 'package:conduit_core/features/hermes/models/hermes_slash_command.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show HermesRunRegistry;
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_reach_wait.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../support/on_fake_time.dart';

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// One socket of the gateway: what it was told, and its incoming frames.
final class _Socket {
  _Socket(this.ready) {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': ready},
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
  }

  final Map<String, Object?> ready;
  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();

  /// `onCancel` gives a cancel a future of the test's own zone: without one it
  /// answers with a shared one that fake time never completes.
  final incoming = StreamController<dynamic>(onCancel: () async {});
}

/// A Desktop Gateway on the legacy wire whose sockets can drop: each
/// connect opens a new socket, whose `gateway.ready` says [epoch] (the
/// process its event numbers belong to). Requests are recorded in order;
/// [handler] answers one in place of the defaults, or throws the message of a
/// refusal. With [authority] it is a session authority, on the canonical wire.
final class _Gateway {
  _Gateway({this.epoch, this.authority = false});

  final bool authority;

  /// A [handler]'s answer that never comes.
  static const Object silent = Object();

  String? epoch;
  final sockets = <_Socket>[];
  final sent = <(String, Map<String, dynamic>)>[];
  Object? Function(String method, Map<String, dynamic> params)? handler;

  /// Whether `session.resume` says a turn runs.
  bool running = false;
  var _seq = 0;

  _Socket get current => sockets.last;

  /// Why no socket reaches it now, and how often one was tried meanwhile.
  Object? away;
  var tried = 0;

  WebSocketChannel connect() {
    if (away case final error?) {
      tried++;
      throw error;
    }
    final socket = _Socket({
      'session_authority': authority,
      // A session authority says it of each session.
      if (epoch != null && !authority) 'replay_epoch': epoch,
    });
    when(() => socket.sink.add(any())).thenAnswer((invocation) {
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
      Map<String, Object?> answer;
      try {
        final result = handler?.call(method, params);
        if (identical(result, silent)) return;
        answer = {'result': result ?? _answer(method, params)};
      } on String catch (refusal) {
        answer = {
          'error': {'code': 4002, 'message': refusal},
        };
      }
      scheduleMicrotask(
        () => socket.incoming.isClosed
            ? null
            : socket.incoming.add(
                jsonEncode({'jsonrpc': '2.0', 'id': id, ...answer}),
              ),
      );
    });
    sockets.add(socket);
    return socket.channel;
  }

  Object? _answer(String method, Map<String, dynamic> params) =>
      switch (method) {
        'session.resume' => {
          'session_id': 'rt-1',
          'stored_session_id': params['session_id'],
          'running': running,
          'info': {
            'desktop_contract': 8,
            if (authority) 'desktop_protocol': kHermesCanonicalGatewayProtocol,
          },
          if (authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'replay_epoch': ?epoch,
          },
        },
        'prompt.submit' =>
          authority ? {'admission_id': 'adm-1'} : {'status': 'streaming'},
        'config.get' => {'value': 'medium'},
        _ => const <String, Object?>{},
      };

  /// The event as the gateway numbers it.
  Map<String, Object?> numbered(String type, Map<String, Object?> payload) => {
    'type': type,
    'session_id': 'rt-1',
    'payload': payload,
    'seq': ++_seq,
  };

  /// Sends [frame] (a [numbered] event) on the open socket.
  void send(Map<String, Object?> frame) => current.incoming.add(
    jsonEncode({'jsonrpc': '2.0', 'method': 'event', 'params': frame}),
  );

  /// The open socket goes down.
  Future<void> drop() => current.incoming.close();

  /// The gateway's process restarted as [newEpoch]: its numbers start
  /// again.
  void restart(String newEpoch) {
    epoch = newEpoch;
    _seq = 0;
  }

  List<Map<String, dynamic>> calls(String method) => [
    for (final (name, params) in sent)
      if (name == method) params,
  ];
}

final class _Rest implements HttpClientAdapter {
  final requests = <String>[];

  /// The session's stored rows, as `/messages` pages them.
  List<Map<String, Object?>> messages = const [];

  /// The next first-page read of the messages: answered with the rows as
  /// they were when it [arrived], once [release] completes.
  ({Completer<void> arrived, Completer<void> release})? hold;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add('${options.method} ${options.uri.path}');
    final query = options.uri.queryParameters;
    final first = query['offset'] == '0';
    final body = jsonEncode(
      options.uri.path == '/api/status'
          ? {'auth_required': false, 'gateway_running': true}
          : options.uri.path.endsWith('/messages')
          ? query['order'] == 'latest' && query['limit'] == '1'
                ? {
                    'messages': messages.reversed.take(1).toList(),
                    'pagination': {'order': 'latest', 'limit': 1, 'offset': 0},
                  }
                : {'messages': first ? messages : <Object?>[]}
          : <String, Object?>{},
    );
    final held = hold;
    if (held != null && first && options.uri.path.endsWith('/messages')) {
      hold = null;
      held.arrived.complete();
      await held.release.future;
    }
    return ResponseBody.fromString(
      body,
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

HermesDesktopApiService _service(
  _Gateway gateway, [
  _Rest? rest,
  AppLifecyclePort? lifecycle,
]) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = rest ?? _Rest(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => gateway.connect(),
    ),
    gatewayStartRetryDelays: const [Duration.zero],
  );
  if (lifecycle != null) service.startLifecycleObservation(lifecycle);
  addTearDown(service.close);
  return service;
}

/// A turn in session `stored-1`: its events, and once Hermes acknowledged
/// the prompt.
Future<({Future<List<HermesRunEvent>> events, Future<void> acknowledged})>
_send(
  HermesDesktopApiService service,
  _Gateway gateway, [
  CancelToken? cancelToken,
]) async {
  final acknowledged = Completer<void>();
  final previous = gateway.handler;
  gateway.handler = (method, params) {
    if (method == 'prompt.submit') {
      scheduleMicrotask(() => scheduleMicrotask(acknowledged.complete));
    }
    return previous?.call(method, params);
  };
  final response = await service.streamDesktopResponse(
    HermesChatInput.text('Tide tables for Saturday?'),
    sessionId: 'stored-1',
    options: const HermesDesktopSessionOptions(),
    cancelToken: cancelToken,
  );
  return (events: response.events.toList(), acknowledged: acknowledged.future);
}

String _text(List<HermesRunEvent> events) =>
    events.whereType<HermesTokenDelta>().map((e) => e.content).join();

void main() {
  setUpAll(() => registerFallbackValue(''));
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  group('an answer with tools in it keeps the words before them, and each '
      'thought at its place', () {
    final cases = [
      for (final entry
          in (jsonDecode(
                File('test/fixtures/hermes_answer_segments.json')
                    .readAsStringSync(),
              ) as Map)['cases']
              as List)
        entry as Map,
    ];

    /// The message at the end of [entry]'s turn. With [dropAfter],
    /// the socket drops after that many events, and the gateway replays the
    /// rest on the next one, or says that it no longer has them ([lost]).
    Future<ChatMessage> answer(Map entry, {int? dropAfter, int lost = 0}) async {
      final gateway = _Gateway(epoch: 'ep-1')..running = true;
      final service = _service(gateway);
      final acknowledged = Completer<void>();
      gateway.handler = (method, _) {
        if (method == 'prompt.submit') {
          scheduleMicrotask(() => scheduleMicrotask(acknowledged.complete));
        }
        return null;
      };
      final response = await service.streamDesktopResponse(
        HermesChatInput.text('When do the boats leave?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026),
      );
      final done = dispatchHermesTurn(
        startTurn: (_) async => response,
        sensitiveValues: const [],
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        appendContent: (text) =>
            message = message.copyWith(content: message.content + text),
        replaceContent: (text) => message = message.copyWith(content: text),
        appendStatus: (_) {},
        updateMessage: (update) => message = update(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );
      await acknowledged.future;
      final events = [
        gateway.numbered('message.start', {'turn_id': 'turn-1'}),
        for (final event in entry['events'] as List)
          gateway.numbered(
            (event as List).first as String,
            Map<String, Object?>.from(event.last as Map),
          ),
        gateway.numbered('session.info', {'running': false}),
      ];
      final live = dropAfter == null ? events.length : dropAfter + 1;
      events.take(live).forEach(gateway.send);
      if (dropAfter != null) {
        final rest = events.skip(live + lost).toList();
        gateway.handler = (method, _) => method == 'session.events.since'
            ? {
                'events': lost > 0 ? <Object?>[] : rest,
                'truncated': lost > 0,
                'epoch': 'ep-1',
              }
            : null;
        await gateway.drop();
        if (lost > 0) {
          while (gateway.calls('session.events.since').isEmpty) {
            await pumpEventQueue();
          }
          await pumpEventQueue();
          rest.forEach(gateway.send);
        }
      }
      await done;
      check(message.error).isNull();
      // What an older gateway is asked would be written to the user's settings.
      check(gateway.calls('config.set').map((params) => params['key']))
          .not((keys) => keys.contains('show_reasoning'));
      return message;
    }

    for (final entry in cases) {
      test('${entry['name']}', () async {
        final events = (entry['events'] as List).length;
        for (final at in [null, for (var i = 0; i < events; i++) i]) {
          final message = await answer(entry, dropAfter: at);
          final because = at == null ? 'no drop' : 'a drop after event $at';
          check(because: because, message.content)
              .equals(entry['answer'] as String);
          check(because: because, [
            for (final thought in hermesThoughtsOf(message.metadata))
              [thought.at, thought.text],
          ]).deepEquals(entry['thoughts'] as List? ?? const []);
        }
      });
    }

    test('and a last sentence whose start was lost with the socket', () async {
      final entry = cases.first;
      // Lost: the second sentence's only delta, or the tool before it too.
      check((await answer(entry, dropAfter: 5, lost: 1)).content)
          .equals(entry['answer'] as String);
      check((await answer(entry, dropAfter: 3, lost: 3)).content)
          .equals(entry['answer'] as String);
    });
  });

  group('thinking that a session authority keeps back', () {
    Future<List<HermesRunEvent>> turn(
      HermesDesktopApiService service,
      _Gateway gateway,
    ) async {
      final sent = await _send(service, gateway);
      await sent.acknowledged;
      gateway
        ..send(gateway.numbered('message.start', {}))
        ..send(gateway.numbered('message.complete', {'text': 'Low at six.'}))
        ..send(gateway.numbered('session.info', {'running': false}));
      return sent.events;
    }

    List<Map<String, dynamic>> asked(_Gateway gateway) => [
      for (final params in gateway.calls('config.set'))
        if (params['key'] == 'show_reasoning') params,
    ];

    test('is asked for only while the user has Hermes show it', () async {
      final gateway = _Gateway(authority: true);
      final service = _service(gateway);
      for (final (display, values) in [
        (null, const <String>[]),
        // Said once, as an earlier run of the app may have said otherwise.
        ('hide', const ['off']),
        ('hide', const ['off']),
        ('show', const ['off', 'on']),
        // Once is enough: `/reasoning hide` in the session stays.
        ('show', const ['off', 'on']),
        ('hide', const ['off', 'on', 'off']),
      ]) {
        gateway.handler = (method, _) => method == 'config.get'
            ? {'value': 'medium', 'display': ?display}
            : null;
        await turn(service, gateway);
        check(because: '$display', [
          for (final params in asked(gateway)) params['value'],
        ]).deepEquals(values);
      }
      // Hermes refuses a request with anything more in it.
      for (final params in asked(gateway)) {
        check(params.keys.toSet().difference(const {
          'session_id',
          'profile',
          'key',
          'value',
        })).isEmpty();
      }
    });

    test('left unanswered, is asked for again beside each message, which waits '
        'only once', () {
      fakeAsync((async) {
        final gateway = _Gateway(authority: true);
        final service = _service(gateway);
        var display = 'show';
        var silent = '';

        /// Sends a message: which requests about its thinking went out before
        /// it did, `!` where the message had to wait for one to time out.
        List<String> say() {
          gateway.handler = (method, params) => switch (method) {
            _ when method == silent && params['key'] != null => _Gateway.silent,
            'config.get' => {'value': 'medium', 'display': display},
            _ => null,
          };
          final from = gateway.sent.length;
          int prompts() => gateway.calls('prompt.submit').length;
          final before = prompts();
          unawaited(turn(service, gateway));
          async.elapse(const Duration(milliseconds: 100));
          final waited = prompts() == before;
          if (waited) async.elapse(const Duration(seconds: 5));
          check(prompts()).equals(before + 1);
          async.elapse(const Duration(seconds: 1));
          final sent = gateway.sent.skip(from).toList();
          final prompt = sent.indexWhere((it) => it.$1 == 'prompt.submit');
          return [
            for (final (method, params) in sent.take(prompt))
              if (method == 'config.get' && params.containsKey('session_id'))
                'ask'
              else if (params['key'] == 'show_reasoning')
                '${params['value']}',
            if (waited) '!',
          ];
        }

        check(say()).deepEquals(['ask', 'on']);
        check(say()).deepEquals(['ask']);
        // Turned off, and the session doesn't say that it heard so.
        display = 'hide';
        silent = 'config.set';
        check(say()).deepEquals(['ask', 'off', '!']);
        check(say()).deepEquals(['ask']);
        // Not twice while one is still out.
        check(say()).deepEquals([]);
        async.elapse(const Duration(seconds: 5));
        // Turned on again since: what was told before is not said again.
        display = 'show';
        silent = '';
        final before = asked(gateway).length;
        check(say()).deepEquals(['ask']);
        check([for (final it in asked(gateway).skip(before)) it['value']])
            .deepEquals(['on']);
        check(say()).deepEquals(['ask']);
        check(asked(gateway)).length.equals(before + 1);
        // Nor is a question without an answer the last one.
        silent = 'config.get';
        check(say()).deepEquals(['ask', '!']);
        display = 'hide';
        silent = '';
        check(say()).deepEquals(['ask']);
        check(asked(gateway).last['value']).equals('off');
        check(say()).deepEquals(['ask']);
      });
    });

    test('is asked for again of a gateway that started again', () async {
      final gateway = _Gateway(authority: true, epoch: 'p1');
      final service = _service(gateway);
      Future<List<Object?>> say() async {
        final before = asked(gateway).length;
        gateway.handler = (method, _) => method == 'config.get'
            ? {'value': 'medium', 'display': 'show'}
            : null;
        await turn(service, gateway);
        return [for (final it in asked(gateway).skip(before)) it['value']];
      }

      check(await say()).deepEquals(['on']);
      await gateway.drop();
      check(because: 'the same process', await say()).deepEquals([]);
      gateway.epoch = 'p2';
      await gateway.drop();
      check(await say()).deepEquals(['on']);
    });

    test('is one question for messages sent at once, and all wait for it', () {
      fakeAsync((async) {
        final gateway = _Gateway(authority: true);
        final service = _service(gateway);
        Iterable<Object> asks() => gateway
            .calls('config.get')
            .where((params) => params.containsKey('session_id'));
        gateway.handler = (method, params) =>
            method == 'config.get' && params.containsKey('session_id')
            ? _Gateway.silent
            : null;
        for (var i = 0; i < 2; i++) {
          service
              .streamDesktopResponse(
                HermesChatInput.text('Tide tables for Saturday?'),
                sessionId: 'stored-1',
                options: const HermesDesktopSessionOptions(),
              )
              .ignore();
        }
        async.elapse(const Duration(seconds: 4));
        check(asks()).length.equals(1);
        check(gateway.calls('prompt.submit')).isEmpty();
        async.elapse(const Duration(seconds: 2));
        check(asks()).length.equals(1);
        check(gateway.calls('prompt.submit')).isNotEmpty();
      });
    });

    test('holds up no message when Hermes refuses', () async {
      final gateway = _Gateway(authority: true)
        ..handler = (method, params) => switch (method) {
          'config.get' => {'value': 'medium', 'display': 'show'},
          'config.set' when params['key'] == 'show_reasoning' =>
            throw 'invalid_params',
          _ => null,
        };
      final events = await turn(_service(gateway), gateway);
      check(asked(gateway)).length.equals(1);
      check(events.whereType<HermesFinalOutput>().single.text)
          .equals('Low at six.');
    });
  });

  group('mixture of agents', () {
    test('its progress, references and aggregator show in the answer\'s '
        'reasoning, as Hermes Desktop shows them', () async {
      final gateway = _Gateway();
      final service = _service(gateway);
      final turn = await _send(service, gateway);
      await turn.acknowledged;

      for (final (type, payload) in <(String, Map<String, Object?>)>[
        ('message.start', {}),
        ('moa.progress', {'label': 'model-a', 'refs_done': 1, 'refs_total': 2}),
        ('moa.progress', {'label': 'model-b', 'refs_done': 2, 'refs_total': 2}),
        ('moa.phase', {'phase': 'aggregator', 'aggregator': 'model-c'}),
        ('moa.aggregating', {'aggregator': 'model-c'}),
        (
          'moa.reference',
          {
            'label': 'model-a',
            'text': 'High tide 06:10.',
            'index': 1,
            'count': 2,
          },
        ),
        ('moa.reference', {'label': 'model-b', 'text': 'Low tide 12:20.'}),
        ('message.complete', {'text': 'High at 06:10, low at 12:20.'}),
        ('session.info', {'running': false}),
      ]) {
        gateway.send(gateway.numbered(type, payload));
      }
      final events = await turn.events;

      check(events.whereType<HermesReasoningDelta>().map((e) => e.content))
          .deepEquals([
            '◇ MoA refs 1/2 — model-a\n',
            '◇ MoA refs 2/2 — model-b\n',
            '◇ MoA aggregating…\n',
            '◇ Reference 1/2 — model-a\nHigh tide 06:10.\n\n',
            '◇ Reference — model-b\nLow tide 12:20.\n\n',
          ]);
      check(events.whereType<HermesRunError>()).isEmpty();
    });
  });

  group('/rollback', () {
    test('is offered where the gateway lists it, and opens the '
        'checkpoints', () {
      final commands = hermesSlashCommandsFromCatalog({
        'pairs': [
          ['/rollback', 'List or restore filesystem checkpoints'],
        ],
        'commands': {
          '/rollback': {'argument_mode': 'text', 'desktop': null},
        },
      });
      check(commands).deepEquals([
        const HermesSlashCommand(
          name: 'rollback',
          description: 'List or restore filesystem checkpoints',
          action: HermesSlashAction.rollback,
          argumentMode: 'text',
        ),
      ]);
    });
  });

  group('checkpoints', () {
    test('are listed newest first, as the gateway keeps them', () async {
      final gateway = _Gateway()
        ..handler = (method, params) => method == 'rollback.list'
            ? {
                'enabled': true,
                'checkpoints': [
                  {
                    'hash': 'b2c3d4e5f6a7',
                    'timestamp': '2026-11-30T10:20:00+00:00',
                    'message': 'before patch notes.md',
                  },
                  {'hash': 'a1b2c3d4e5f6', 'timestamp': '', 'message': ''},
                ],
              }
            : null;
      final service = _service(gateway);

      final checkpoints = await service.listCheckpoints('stored-1');

      check(checkpoints.enabled).isTrue();
      check(checkpoints.checkpoints).deepEquals([
        HermesCheckpoint(
          hash: 'b2c3d4e5f6a7',
          timestamp: DateTime.utc(2026, 11, 30, 10, 20),
          message: 'before patch notes.md',
        ),
        const HermesCheckpoint(hash: 'a1b2c3d4e5f6'),
      ]);
      final asked = gateway.calls('rollback.list').single;
      check(asked['session_id']).equals('rt-1');
    });

    test('a gateway that takes none says so', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'rollback.list'
            ? {'enabled': false, 'checkpoints': <Object?>[]}
            : null;
      final checkpoints = await _service(gateway).listCheckpoints('stored-1');
      check(checkpoints.enabled).isFalse();
      check(checkpoints.checkpoints).isEmpty();
    });

    test('a diff names the files a restore changes', () async {
      final gateway = _Gateway()
        ..handler = (method, params) => method == 'rollback.diff'
            ? {
                'stat':
                    ' notes.md     | 4 ++--\n src/tide.py | 1 +\n'
                    ' 2 files changed, 3 insertions(+), 2 deletions(-)',
                'diff': '--- a/notes.md\n+++ b/notes.md\n',
                'rendered': '\u001b[31m-\u001b[0m',
              }
            : null;
      final diff = await _service(gateway)
          .checkpointDiff('stored-1', 'b2c3d4e5f6a7');

      check(diff.files).deepEquals(['notes.md', 'src/tide.py']);
      check(diff.diff).equals('--- a/notes.md\n+++ b/notes.md\n');
      check(gateway.calls('rollback.diff').single['hash'])
          .equals('b2c3d4e5f6a7');
    });

    /// A checkpoint read that names an error (an expired checkpoint) is
    /// refused, never shown as an empty diff or list.
    test('a diff or list that names an error is refused', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => switch (method) {
          'rollback.diff' || 'rollback.list' => {'error': 'Checkpoint expired'},
          _ => null,
        };
      final service = _service(gateway);
      await check(service.checkpointDiff('stored-1', 'b2c3d4e5'))
          .throws<HermesDesktopRpcException>();
      await check(service.listCheckpoints('stored-1'))
          .throws<HermesDesktopRpcException>();
    });

    test('a restore that rewound the conversation has the chat read '
        'again', () async {
      final gateway = _Gateway()
        ..handler = (method, params) => method == 'rollback.restore'
            ? {
                'success': true,
                'restored_to': 'b2c3d4e5',
                'restored_files': ['notes.md'],
                'skipped_user_edits': ['draft.txt'],
                'history_removed': 2,
              }
            : null;
      final service = _service(gateway);
      final changed = service.transcriptChanges.first;

      final result = await service.restoreCheckpoint('stored-1', 'b2c3d4e5');

      check(result.success).isTrue();
      check(result.restoredFiles).deepEquals(['notes.md']);
      check(result.skippedUserEdits).deepEquals(['draft.txt']);
      check(result.historyRemoved).equals(2);
      check(await changed).equals('stored-1');
      final asked = gateway.calls('rollback.restore').single;
      check(asked['hash']).equals('b2c3d4e5');
      // A whole restore keeps the user's own edits: never `all`.
      check(asked.containsKey('all')).isFalse();
      check(asked.containsKey('file_path')).isFalse();
    });

    /// Ordering: a read of the history starts (held here); the restore
    /// takes two turns off on the gateway; then the read ends, with the
    /// turns from before. It is not kept, so the chat's next read is the
    /// gateway's shortened history, not the longer copy.
    test('a read begun before a restore never brings back the turns it took '
        'off', () async {
      final rows = [
        {'id': 11, 'role': 'user', 'content': 'Draft the harbour notice'},
        {'id': 12, 'role': 'assistant', 'content': 'Drafted.'},
        {'id': 13, 'role': 'user', 'content': 'Now add the tide times'},
        {'id': 14, 'role': 'assistant', 'content': 'Added.'},
      ];
      final rest = _Rest()..messages = rows;
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'rollback.restore'
            ? {'success': true, 'history_removed': 2}
            : null;
      final service = _service(gateway, rest);
      final held = (arrived: Completer<void>(), release: Completer<void>());
      addTearDown(() {
        if (!held.release.isCompleted) held.release.complete();
      });
      rest.hold = held;

      final early = service.getSessionMessages('stored-1');
      await held.arrived.future;
      rest.messages = rows.take(2).toList();
      final restored = await service.restoreCheckpoint('stored-1', 'b2c3d4e5');
      check(restored.historyRemoved).equals(2);
      held.release.complete();
      check(await early).length.equals(4);

      final reload = await service.getSessionMessages('stored-1');
      check(reload.map((row) => row['id'])).deepEquals([11, 12]);
    });

    test('a refused restore says why', () async {
      final gateway = _Gateway()
        ..handler = (method, _) => method == 'rollback.restore'
            ? {'success': false, 'error': 'checkpoint not found'}
            : null;
      final result = await _service(gateway)
          .restoreCheckpoint('stored-1', 'ffffffff');
      check(result.success).isFalse();
      check(result.error).equals('checkpoint not found');
    });
  });

  group('a reply another client runs', () {
    /// Ordering: the chat is read while another client's reply runs (Hermes
    /// says the session is running), then the reply's words arrive, then
    /// its end. The chat shows the reply as running until it is read again.
    test('has the chat read again when it ends, though its words came '
        'first', () async {
      final gateway = _Gateway()..running = true;
      final service = _service(gateway);
      final changes = <String>[];
      service.transcriptChanges.listen(changes.add);
      await service.getSessionMessagesPage('stored-1');
      check(service.turnStateFor('stored-1'))
          .equals(HermesDesktopTurnState.running);

      gateway
        ..send(gateway.numbered('message.start', {}))
        ..send(gateway.numbered('message.delta', {'text': 'Tide '}))
        ..send(gateway.numbered('message.complete', {'text': 'Tide tables.'}))
        ..send(gateway.numbered('session.info', {'running': false}));
      await pumpEventQueue();

      check(service.turnStateFor('stored-1'))
          .equals(HermesDesktopTurnState.idle);
      check(changes).contains('stored-1');
    });
  });

  group('a socket that drops mid-turn', () {
    /// Starts a turn, has it write "Tide " and drops the socket; the
    /// reconnect finds the turn over.
    Future<
      ({
        Future<List<HermesRunEvent>> events,
        HermesDesktopApiService service,
        List<String> transcriptChanges,
      })
    >
    dropMidTurn(
      _Gateway gateway, {
      _Rest? rest,
      AppLifecyclePort? lifecycle,
      Object? away,
      CancelToken? cancelToken,
    }) async {
      final service = _service(gateway, rest, lifecycle);
      final changes = <String>[];
      service.transcriptChanges.listen(changes.add);
      final turn = await _send(service, gateway, cancelToken);
      await turn.acknowledged;
      gateway
        ..send(gateway.numbered('message.start', {}))
        ..send(gateway.numbered('message.delta', {'text': 'Tide '}));
      // What the gateway goes on to say while the socket is down.
      gateway
        ..handler = null
        ..away = away;
      await gateway.drop();
      return (
        events: turn.events,
        service: service,
        transcriptChanges: changes,
      );
    }

    List<bool> reach(List<HermesRunEvent> events) => [
      for (final event in events.whereType<HermesReach>()) event.reached,
    ];

    /// Ordering: the socket drops, and the network is not back for the first
    /// tries. The turn stays open and says nothing of its end; the gateway, once
    /// reached, says that it is over.
    fakeTimeTest('waits for a gateway it can\'t reach, and ends as that one '
        'says', () async {
      final gateway = _Gateway()..running = true;
      final dropped = await dropMidTurn(
        gateway,
        away: const SocketException('Network is unreachable'),
      );
      await Future<void>.delayed(const Duration(seconds: 20));
      check(gateway.tried).isGreaterThan(3);
      gateway
        ..running = false
        ..away = null;

      final events = await dropped.events;

      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.last).isA<HermesRunDone>();
      check(reach(events)).deepEquals([false, true]);
      check(dropped.transcriptChanges).deepEquals(['stored-1']);
    });

    fakeTimeTest('says that the end is not known once it was out of reach for '
        'long, and at once where it is refused', () async {
      for (final (away, tries) in [
        (
          const SocketException('Network is unreachable'),
          kHermesReachDelays.length + 1,
        ),
        (StateError('Hermes requires a sign-in.'), 1),
      ]) {
        final gateway = _Gateway()..running = true;
        final dropped = await dropMidTurn(gateway, away: away);
        final events = await dropped.events;

        check(gateway.tried).equals(tries);
        check(events.whereType<HermesRunError>().single.code)
            .equals(AnswerErrorCode.hermesUnsure);
      }
    });

    /// Ordering: a gateway takes each new socket, and drops it as it is asked for
    /// the session. A pause lies between the tries, and the turn is told that the
    /// gateway is out of reach, once.
    fakeTimeTest(
      'one that takes the socket and drops it is tried again after a '
      'pause each time',
      () async {
        final gateway = _Gateway()..running = true;
        final dropped = await dropMidTurn(gateway);
        gateway.handler = (method, params) {
          if (method != 'session.resume' || gateway.sockets.length > 30) {
            return null;
          }
          scheduleMicrotask(gateway.drop);
          return _Gateway.silent;
        };

        final events = await dropped.events;

        // The turn's first socket, and one for each try.
        check(gateway.sockets).length.equals(kHermesReachDelays.length + 2);
        check(reach(events)).deepEquals([false]);
        check(events.whereType<HermesRunError>().single.code)
            .equals(AnswerErrorCode.hermesUnsure);
      },
    );

    /// A stop ends the wait for the gateway too: nothing tries it afterwards.
    fakeTimeTest(
      'one that is out of reach is not tried again after a stop',
      () async {
        final gateway = _Gateway()..running = true;
        final cancelToken = CancelToken();
        final dropped = await dropMidTurn(
          gateway,
          away: const SocketException('Network is unreachable'),
          cancelToken: cancelToken,
        );
        await Future<void>.delayed(const Duration(seconds: 5));
        final before = gateway.tried;
        check(before).isGreaterThan(1);
        cancelToken.cancel();

        final events = await dropped.events;
        await Future<void>.delayed(const Duration(minutes: 5));
        check(gateway.tried).equals(before);
        check(
          events.whereType<HermesRunError>().where(
            (it) => it.code == AnswerErrorCode.hermesUnsure,
          ),
        ).isEmpty();
      },
    );

    group('and a gateway that can\'t say whether the prompt ran', () {
      const prompt = {
        'id': 11,
        'role': 'user',
        'content': 'Tide tables for Saturday?',
      };
      const reply = {'id': 12, 'role': 'assistant', 'content': 'Low at six.'};
      const step = {
        'id': 12,
        'role': 'assistant',
        'content': 'I look it up.',
        'tool_calls': [
          {
            'id': 'call-1',
            'type': 'function',
            'function': {'name': 'web_search', 'arguments': '{}'},
          },
        ],
      };

      /// The turn's events, in a chat that had the rows [before] as it was sent,
      /// and [after] once the socket was back.
      Future<List<HermesRunEvent>> events({
        List<Map<String, Object?>> before = const [],
        required List<Map<String, Object?>> after,
        Object? Function(int asked)? receipt,
        _Gateway? gateway,
      }) async {
        gateway ??= _Gateway(authority: true);
        final rest = _Rest()..messages = before;
        final dropped = await dropMidTurn(gateway, rest: rest);
        // The turn reads the newest row beside its submit.
        await pumpEventQueue();
        rest.messages = after;
        var asked = 0;
        gateway.handler = (method, _) => method == 'prompt.receipt'
            ? (receipt ?? (_) => throw 'storage_unavailable')(++asked)
            : null;
        return dropped.events;
      }

      for (final (what, before, after, whole) in [
        (
          'has the whole reply',
          const <Map<String, Object?>>[],
          [prompt, reply],
          true,
        ),
        (
          'has only a step of it',
          const <Map<String, Object?>>[],
          [prompt, step],
          false,
        ),
        (
          'has the whole reply to words asked before',
          [
            {...prompt, 'id': 1},
            {...reply, 'id': 2},
          ],
          [
            {...prompt, 'id': 1},
            {...reply, 'id': 2},
            prompt,
            reply,
          ],
          true,
        ),
        (
          'has the same words from earlier',
          [prompt, reply],
          [prompt, reply],
          false,
        ),
      ]) {
        fakeTimeTest('goes by the chat, which $what', () async {
          final errors = (await events(
            before: before,
            after: after,
          )).whereType<HermesRunError>();
          if (whole) {
            check(errors).isEmpty();
          } else {
            check(errors.single.code).equals(AnswerErrorCode.hermesUnsure);
          }
        });
      }

      /// Ordering: the socket drops mid-turn, and Hermes is lost again while it is
      /// asked for the prompt's receipt. The turn waits, takes the session up again,
      /// and ends by the receipt that it gets then.
      for (final drops in [false, true]) {
        fakeTimeTest('is asked again after a wait where that question '
            '${drops ? 'loses the socket' : 'times out'}', () async {
          final gateway = _Gateway(authority: true);
          final got = await events(
            gateway: gateway,
            after: const [],
            receipt: (asked) {
              if (asked > 1) {
                return {'admission_id': 'adm-1', 'status': 'terminal'};
              }
              if (drops) scheduleMicrotask(gateway.drop);
              return _Gateway.silent;
            },
          );
          check(got.whereType<HermesRunError>()).isEmpty();
          check(got.last).isA<HermesRunDone>();
          check(reach(got)).deepEquals([false, true]);
          // As it was sent, after the drop, and after the wait.
          check(gateway.calls('session.resume')).length.equals(3);
        });
      }
    });

    /// Ordering: the socket drops while the app is in the background, where the
    /// phone gives it no network. Nothing ends the turn there; as the app comes to
    /// the front it is tried at once, and again a moment later.
    fakeTimeTest('is not ended in the background, and is tried at once as the '
        'app comes back', () async {
      final lifecycle = FakeAppLifecycle()..emit(AppLifecyclePhase.paused);
      final gateway = _Gateway()..running = true;
      final dropped = await dropMidTurn(
        gateway,
        lifecycle: lifecycle,
        away: const SocketException('Failed host lookup'),
      );
      var ended = false;
      unawaited(dropped.events.then((_) => ended = true));
      await Future<void>.delayed(const Duration(minutes: 30));
      check(ended).isFalse();

      final before = gateway.tried;
      lifecycle.emit(AppLifecyclePhase.resumed);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      check(gateway.tried).isGreaterThan(before);
      check(ended).isFalse();
      gateway
        ..running = false
        ..away = null;
      await Future<void>.delayed(const Duration(seconds: 5));
      final events = await dropped.events;
      check(events.whereType<HermesRunError>()).isEmpty();
    });

    List<Map<String, Object?>> missed(_Gateway gateway) => [
      gateway.numbered('message.delta', {'text': 'tables are '}),
      gateway.numbered('message.delta', {'text': 'posted.'}),
      gateway.numbered('message.complete', {'text': 'Tide tables are posted.'}),
      gateway.numbered('session.info', {'running': false}),
    ];

    test('replays what it missed from the same gateway, instead of reading '
        'the history again', () async {
      final gateway = _Gateway(epoch: 'ep-1');
      late List<Map<String, Object?>> since;
      final dropped = await dropMidTurn(gateway);
      since = missed(gateway);
      gateway.handler = (method, params) => method == 'session.events.since'
          ? {
              'events': since,
              'latest_seq': 6,
              'truncated': false,
              'count': since.length,
              'epoch': 'ep-1',
              'open_requests': <Object?>[],
            }
          : null;

      final events = await dropped.events;

      check(_text(events)).equals('Tide tables are posted.');
      check(events.whereType<HermesRunError>()).isEmpty();
      final asked = gateway.calls('session.events.since').single;
      check(asked['session_id']).equals('rt-1');
      check(asked['last_seen']).equals(2);
      check(dropped.transcriptChanges).isEmpty();
    });

    /// Ordering: the socket drops after "Tide "; the replay of "tables
    /// are " is out when the new socket's live "posted.", completion and
    /// idle arrive. The live words are held and follow the replayed ones.
    test('live words that come before the missed ones follow them', () async {
      final gateway = _Gateway(epoch: 'ep-1');
      final dropped = await dropMidTurn(gateway);
      final since = [
        gateway.numbered('message.delta', {'text': 'tables are '}),
      ];
      final live = [
        gateway.numbered('message.delta', {'text': 'posted.'}),
        gateway.numbered('message.complete', {
          'text': 'Tide tables are posted.',
        }),
        gateway.numbered('session.info', {'running': false}),
      ];
      gateway.handler = (method, params) {
        if (method != 'session.events.since') return null;
        // The new socket's live events arrive before the replay's answer.
        live.forEach(gateway.send);
        return {
          'events': since,
          'latest_seq': 3,
          'truncated': false,
          'count': since.length,
          'epoch': 'ep-1',
          'open_requests': <Object?>[],
        };
      };

      final events = await dropped.events;

      check(_text(events)).equals('Tide tables are posted.');
      check(events.whereType<HermesRunError>()).isEmpty();
      check(dropped.transcriptChanges).isEmpty();
    });

    /// Ordering: the socket drops; on the new one, the replay request is
    /// out when that socket drops too. The turn must be reconciled again
    /// (here the second replay brings the rest), never left open.
    test(
      'a socket that drops again during the replay is reconciled again',
      () async {
        final gateway = _Gateway(epoch: 'ep-1')..running = true;
        final dropped = await dropMidTurn(gateway);
        final since = missed(gateway);
        var asked = 0;
        gateway.handler = (method, params) {
          if (method != 'session.events.since') return null;
          if (++asked == 1) {
            unawaited(gateway.drop());
            return const <String, Object?>{};
          }
          return {
            'events': since,
            'latest_seq': 6,
            'truncated': false,
            'count': since.length,
            'epoch': 'ep-1',
            'open_requests': <Object?>[],
          };
        };

        final events = await dropped.events;

        check(asked).equals(2);
        check(_text(events)).equals('Tide tables are posted.');
        // The first drop's gap was never filled: the history is read again.
        check(dropped.transcriptChanges).deepEquals(['stored-1']);
      },
    );

    /// Ordering: the socket drops; on the new one, `session.resume` is out
    /// when that socket drops too. The cut-off resume is another drop, not
    /// a refusal: a third socket finds the turn over, which ends without an
    /// error, and its history is read again.
    test(
      'a socket that drops again during the resume is reconciled again',
      () async {
        final gateway = _Gateway()..running = true;
        final dropped = await dropMidTurn(gateway);
        var resumes = 0;
        gateway.handler = (method, params) {
          if (method != 'session.resume') return null;
          if (++resumes == 1) {
            unawaited(gateway.drop());
            return const <String, Object?>{};
          }
          gateway.running = false;
          return null;
        };

        final events = await dropped.events;

        check(resumes).equals(2);
        check(events.whereType<HermesRunError>()).isEmpty();
        check(events.last).isA<HermesRunDone>();
        check(dropped.transcriptChanges).deepEquals(['stored-1']);
      },
    );

    /// Ordering: the replay request is out while more live events arrive
    /// than the hold keeps; the oldest are dropped. The replay cannot bring
    /// them back, so the history is read again when the turn ends.
    test('held events past the bound have the history read again', () async {
      final gateway = _Gateway(epoch: 'ep-1');
      final dropped = await dropMidTurn(gateway);
      gateway.handler = (method, params) {
        if (method != 'session.events.since') return null;
        for (var i = 0; i < 4100; i++) {
          gateway.send(gateway.numbered('message.delta', {'text': '.'}));
        }
        gateway
          ..send(gateway.numbered('message.complete', {'text': 'Done.'}))
          ..send(gateway.numbered('session.info', {'running': false}));
        return {
          'events': <Object?>[],
          'latest_seq': 2,
          'truncated': false,
          'count': 0,
          'epoch': 'ep-1',
          'open_requests': <Object?>[],
        };
      };

      await dropped.events;

      check(dropped.transcriptChanges).deepEquals(['stored-1']);
    });

    /// Ordering: a gateway without replay; on the new socket the turn's
    /// completion and idle arrive before the resume's answer, so the turn
    /// ends live. What the socket missed never came back: the history is
    /// read again however the turn ended.
    test('a turn that ends live after an unfilled gap has its history read '
        'again', () async {
      final gateway = _Gateway()..running = true;
      final dropped = await dropMidTurn(gateway);
      gateway.handler = (method, params) {
        if (method != 'session.resume') return null;
        gateway
          ..send(gateway.numbered('message.complete', {'text': 'Done.'}))
          ..send(gateway.numbered('session.info', {'running': false}));
        return null;
      };

      await dropped.events;

      check(dropped.transcriptChanges).deepEquals(['stored-1']);
    });

    test('reads the history again when the gateway restarted since', () async {
      final gateway = _Gateway(epoch: 'ep-1');
      final dropped = await dropMidTurn(gateway);
      gateway.epoch = 'ep-2';

      final events = await dropped.events;

      check(gateway.calls('session.events.since')).isEmpty();
      check(dropped.transcriptChanges).deepEquals(['stored-1']);
      check(events.last).isA<HermesRunDone>();
    });

    test('reads the history again when the gateway lost some of what it '
        'missed', () async {
      final gateway = _Gateway(epoch: 'ep-1');
      final dropped = await dropMidTurn(gateway);
      final since = missed(gateway);
      gateway.handler = (method, params) => method == 'session.events.since'
          ? {
              'events': since.skip(1).toList(),
              'latest_seq': 6,
              'truncated': true,
              'count': 3,
              'epoch': 'ep-1',
              'open_requests': <Object?>[],
            }
          : null;

      final events = await dropped.events;

      check(_text(events)).equals('Tide ');
      check(dropped.transcriptChanges).deepEquals(['stored-1']);
    });

    test('a gateway that keeps no replay is not asked for one', () async {
      final gateway = _Gateway();
      final dropped = await dropMidTurn(gateway);

      await dropped.events;

      check(gateway.calls('session.events.since')).isEmpty();
      check(dropped.transcriptChanges).deepEquals(['stored-1']);
    });

    test('a turn the held events end after a failed replay has its '
        'history read again', () async {
      final gateway = _Gateway(epoch: 'ep-1')..running = true;
      final dropped = await dropMidTurn(gateway);
      final since = missed(gateway);
      gateway.handler = (method, params) {
        if (method != 'session.events.since') return null;
        // The idle that ends the turn comes live, while the replay is out.
        gateway.send(since.last);
        return {
          'events': <Object?>[],
          'latest_seq': 6,
          'truncated': true,
          'count': 0,
          'epoch': 'ep-1',
          'open_requests': <Object?>[],
        };
      };

      final events = await dropped.events;

      check(events.last).isA<HermesRunDone>();
      check(dropped.transcriptChanges).deepEquals(['stored-1']);
    });

    test('a restarted gateway numbers its events afresh, and they are '
        'shown', () async {
      final gateway = _Gateway(epoch: 'ep-1')..running = true;
      final dropped = await dropMidTurn(gateway);
      gateway.restart('ep-2');
      gateway.handler = (method, params) {
        // The new process goes on with the turn, numbered from 1 again, as
        // the turn's first words were.
        if (method == 'session.resume') missed(gateway).forEach(gateway.send);
        return null;
      };

      final events = await dropped.events;

      check(gateway.calls('session.events.since')).isEmpty();
      check(_text(events)).equals('Tide tables are posted.');
    });
  });

  group('events before the prompt is acknowledged', () {
    test('a numbered reply that comes first is shown once it is', () async {
      final gateway = _Gateway(epoch: 'ep-1');
      gateway.handler = (method, params) {
        if (method != 'prompt.submit') return null;
        // A fast turn, all of it before the submit's answer.
        for (final (type, payload) in <(String, Map<String, Object?>)>[
          ('message.start', {}),
          ('message.delta', {'text': 'Tide tables.'}),
          ('message.complete', {'text': 'Tide tables.'}),
          ('session.info', {'running': false}),
        ]) {
          gateway.send(gateway.numbered(type, payload));
        }
        return null;
      };
      final service = _service(gateway);
      final response = await service.streamDesktopResponse(
        HermesChatInput.text('Tide tables for Saturday?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
      );

      final events = await response.events.toList();

      check(_text(events)).equals('Tide tables.');
      check(events.whereType<HermesRunError>()).isEmpty();
    });
  });

  group('search and export', () {
    test('a search hit reads the gateway\'s row, its match marked as '
        'Conduit marks one, on one line', () {
      check(
        HermesSessionSearchHit.fromJson({
          'session_id': 'tip-2',
          'lineage_root': 'root-1',
          'title': 'Harbour notice',
          'snippet': 'the >>>tide<<<\n\nturns at six',
          'last_active': 1764498000,
        }),
      ).equals(
        HermesSessionSearchHit(
          sessionId: 'tip-2',
          title: 'Harbour notice',
          snippet: 'the \u2068tide\u2069 turns at six',
          updatedAt: DateTime.fromMillisecondsSinceEpoch(1764498000000),
        ),
      );
    });
  });
}
