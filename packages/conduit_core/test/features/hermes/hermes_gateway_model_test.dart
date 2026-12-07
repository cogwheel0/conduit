import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// A custom provider's endpoint: a pick of its models goes with it, and
/// nothing outside core ever sees it.
const _endpoint = 'http://10.9.8.7:8491/v1';
const _secret = 'synthetic-aux-key-41c9';

const _current = HermesModelChoice(provider: 'custom', model: 'demo-model');
const _wanted = HermesModelChoice(provider: 'custom', model: 'demo-model-2');

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A Desktop Gateway's socket: answers `model.options` with [providers],
/// anything else with an empty object.
final class _Socket {
  _Socket() {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': <String, Object?>{}},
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
      sent.add(method);
      if (method == 'model.options') onOptions?.call();
      final result = method == 'model.options'
          ? (optionsReply ?? {'providers': providers})
          : const <String, Object?>{};
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
        ),
      );
    });
  }

  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <String>[];

  /// Run as `model.options` is answered (another client acting meanwhile).
  void Function()? onOptions;

  /// Answers `model.options` instead of [providers].
  Map<String, Object?>? optionsReply;
  List<Object?> providers = [
    {
      'slug': 'custom',
      'name': 'Lab',
      'api_url': _endpoint,
      'models': ['demo-model', 'demo-model-2'],
      'capabilities': {
        'demo-model-2': {'reasoning': true, 'fast': true},
      },
    },
    {
      'slug': 'openrouter',
      'authenticated': false,
      'models': ['not-set-up'],
    },
  ];
}

/// The gateway's REST side: the default model is [main]; `/api/model/set`
/// answers [setStatus] with [setReply] (or ok), stores the pick unless
/// [keeps] is false, and holds a pick for a confirmation while [holds].
final class _Rest implements HttpClientAdapter {
  HermesModelChoice? main = _current;

  /// The model `/api/model/info` describes, when not [main] (the default
  /// changed elsewhere between the two reads).
  HermesModelChoice? infoModel;

  /// What `/api/status` says: a dashboard sign-in's gateway requires one.
  bool authRequired = false;
  bool keeps = true;
  bool holds = false;
  int setStatus = 200;
  String setDetail = 'Restart required: $_secret';
  Map<String, Object?>? setReply;

  /// The reads of `/api/model/auxiliary` (counting from 1) that fail.
  final readFails = <int>{};
  var _reads = 0;

  final sets = <Map<String, Object?>>[];
  final queries = <String, Map<String, String>>{};

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    queries[path] = options.uri.queryParameters;
    (int, Object?) answer;
    switch (path) {
      case '/api/status':
        answer = (
          200,
          {'auth_required': authRequired, 'gateway_running': true},
        );
      case '/api/model/auxiliary':
        _reads++;
        answer = readFails.contains(_reads)
            ? (500, {'detail': 'Failed to read auxiliary config'})
            : (
                200,
                {
                  'tasks': [
                    {
                      'task': 'vision',
                      'provider': 'custom',
                      'base_url': _endpoint,
                      'model': 'x',
                    },
                  ],
                  'main': {
                    'provider': main?.provider ?? '',
                    'model': main?.model ?? '',
                  },
                },
              );
      case '/api/model/info':
        final described = infoModel ?? main;
        answer = (
          200,
          {
            'model': described?.model ?? '',
            'provider': described?.provider ?? '',
            'auto_context_length': 131072,
          },
        );
      case '/api/model/set':
        final body = Map<String, Object?>.from(
          (options.data is String
                  ? jsonDecode(options.data as String)
                  : options.data)
              as Map,
        );
        sets.add(body);
        if (setStatus != 200) {
          answer = (setStatus, {'detail': setDetail});
        } else if (holds && body['confirm_expensive_model'] != true) {
          answer = (
            200,
            {
              'ok': false,
              'confirm_required': true,
              'confirm_message':
                  '!!! EXPENSIVE MODEL WARNING !!!\n\x07Input: '
                  r'$30.00/M',
            },
          );
        } else {
          if (keeps) {
            main = HermesModelChoice(
              provider: body['provider']! as String,
              model: body['model']! as String,
            );
          }
          answer = (
            200,
            setReply ??
                {
                  'ok': true,
                  'provider': body['provider'],
                  'model': body['model'],
                  'base_url': body['base_url'],
                  'gateway_tools': <String>[],
                  'stale_aux': <Object?>[],
                },
          );
        }
      default:
        answer = (404, {'detail': 'Not Found'});
    }
    return ResponseBody.fromString(
      jsonEncode(answer.$2),
      answer.$1,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

/// A dashboard sign-in's bridge: the default is [_current]; POST
/// `/api/model/set` answers [setStatus] with [setDetail].
final class _Bridge implements HermesDashboardBridge {
  int setStatus = 200;
  String setDetail = '';
  var sets = 0;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async {
    if (beforeSend?.call() == false) {
      throw const HermesDashboardRequestWithdrawn();
    }
    if (url.path == '/api/auth/ws-ticket') {
      return (status: 200, body: '{"ticket":"synthetic-ticket"}');
    }
    if (url.path == '/api/model/set') {
      sets++;
      return (status: setStatus, body: jsonEncode({'detail': setDetail}));
    }
    if (url.path == '/api/model/auxiliary') {
      return (
        status: 200,
        body: jsonEncode({
          'tasks': <Object?>[],
          'main': {'provider': _current.provider, 'model': _current.model},
        }),
      );
    }
    return (status: 200, body: '{"auth_required":true}');
  }

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

final class _Records implements LogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? data,
  }) => lines.add('$message $error $data');
}

(HermesDesktopApiService, _Rest, _Socket) _service() {
  final rest = _Rest();
  final socket = _Socket();
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopProfile: 'ops',
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = rest,
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => socket.channel,
    ),
    gatewayStartRetryDelays: const [Duration.zero],
  );
  addTearDown(() async {
    service.close();
    await socket.incoming.close();
  });
  return (service, rest, socket);
}

void main() {
  late _Records logs;
  setUp(() {
    logs = _Records();
    DebugLogger.sink = logs;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
  });

  test(
    'a read gives the default, the models of providers that are set up '
    'and the detected context length, for the connection\'s profile',
    () async {
      final (service, rest, _) = _service();

      final model = await service.gatewayModel();

      check(model.current).equals(_current);
      check(model.detectedContextLength).equals(131072);
      check(model.options.map((o) => o.choice)).deepEquals([_current, _wanted]);
      check(model.options.last)
        ..has((o) => o.reasoning, 'reasoning').equals(true)
        ..has((o) => o.fast, 'fast').isTrue();
      check(model.options.first.reasoning).isNull();
      // Each is shown under its provider's name as the gateway gives it,
      // or its slug when it gives none.
      check(model.options.map((o) => o.providerName))
          .deepEquals(['Lab', 'Lab']);
      check(
        parseHermesGatewayCatalogue({
          'providers': [
            {
              'slug': 'harbor',
              'name': ' \n',
              'models': ['m'],
            },
          ],
        }).options.single.providerName,
      ).equals('harbor');
      for (final path in ['/api/model/auxiliary', '/api/model/info']) {
        check(because: path, rest.queries[path]?['profile']).equals('ops');
      }

      // A size detected for another model than the default read is not
      // this one's.
      rest.infoModel = const HermesModelChoice(
        provider: 'custom',
        model: 'changed-elsewhere',
      );
      check((await service.gatewayModel()).detectedContextLength).isNull();
      rest.infoModel = null;

      // A gateway with no default reads as none; one whose config can't be
      // read is a failure, never "none".
      rest.main = null;
      check((await service.gatewayModel()).current).isNull();
      rest.readFails.add(4);
      await check(service.gatewayModel()).throws<Object>();
    },
  );

  group('a change of the default model', () {
    test('is made when the read after shows it, and goes with its '
        'provider\'s endpoint', () async {
      final (service, rest, _) = _service();
      rest.setReply = {
        'ok': true,
        'provider': 'custom',
        'model': 'demo-model-2',
        'gateway_tools': ['web', 'bad name!'],
        'stale_aux': [
          {'task': 'vision', 'provider': 'openrouter', 'model': 'x'},
        ],
        'notice': 'Uses a\u0000 large window.',
      };

      final change = await service.changeGatewayModel(_wanted, seen: _current);

      check(change.outcome).equals(HermesGatewayModelOutcome.made);
      check(change.current).equals(_wanted);
      check(change.staleTasks).deepEquals(['vision']);
      check(change.routedTools).deepEquals(['web']);
      check(change.notice).equals('Uses a  large window.');
      check(rest.sets).deepEquals([
        {
          'scope': 'main',
          'provider': 'custom',
          'model': 'demo-model-2',
          'base_url': _endpoint,
        },
      ]);
      check(rest.queries['/api/model/set']?['profile']).equals('ops');
    });

    test('ends by its rule on every answer the gateway gives', () async {
      final cases =
          <
            (
              String,
              void Function(_Rest),
              HermesGatewayModelOutcome,
              HermesGatewayModelReason?,
              int,
            )
          >[
            (
              'changed elsewhere: nothing sent',
              (rest) => rest.main = const HermesModelChoice(
                provider: 'custom',
                model: 'other',
              ),
              HermesGatewayModelOutcome.refused,
              HermesGatewayModelReason.changedElsewhere,
              0,
            ),
            (
              'a restart needed',
              (rest) => rest.setStatus = 503,
              HermesGatewayModelOutcome.refused,
              HermesGatewayModelReason.restartRequired,
              1,
            ),
            (
              'a pick refused',
              (rest) => rest.setStatus = 400,
              HermesGatewayModelOutcome.refused,
              HermesGatewayModelReason.rejected,
              1,
            ),
            (
              'a locked setting',
              (rest) => rest
                ..setStatus = 403
                ..setDetail = 'model.default is locked by the managed level',
              HermesGatewayModelOutcome.refused,
              HermesGatewayModelReason.locked,
              1,
            ),
            (
              'ok, but not kept',
              (rest) => rest.keeps = false,
              HermesGatewayModelOutcome.refused,
              HermesGatewayModelReason.notStored,
              1,
            ),
            (
              'no clear answer',
              (rest) => rest.setStatus = 502,
              HermesGatewayModelOutcome.unknown,
              null,
              1,
            ),
            (
              'no read after it',
              (rest) => rest
                ..setStatus = 502
                ..readFails.add(2),
              HermesGatewayModelOutcome.unknown,
              HermesGatewayModelReason.unverified,
              1,
            ),
            (
              'no read before it: nothing sent',
              (rest) => rest.readFails.add(1),
              HermesGatewayModelOutcome.refused,
              HermesGatewayModelReason.failed,
              0,
            ),
          ];
      for (final (name, arrange, outcome, reason, sets) in cases) {
        final (service, rest, _) = _service();
        arrange(rest);

        final change = await service.changeGatewayModel(
          _wanted,
          seen: _current,
        );

        check(because: name, change.outcome).equals(outcome);
        check(because: name, change.reason).equals(reason);
        check(because: name, rest.sets).length.equals(sets);
      }
    });

    test('one no longer current right before it goes is withdrawn, '
        'unsent', () async {
      final (service, rest, _) = _service();

      final change = await service.changeGatewayModel(
        _wanted,
        seen: _current,
        stillCurrent: () => false,
      );

      check(change.outcome).equals(HermesGatewayModelOutcome.refused);
      check(rest.sets).isEmpty();
    });

    test('held for a confirmation writes nothing and gives the gateway\'s '
        'words, cleaned; confirmed, it is sent once more, and a second hold '
        'is a refusal', () async {
      final (service, rest, _) = _service();
      rest.holds = true;

      final held = await service.changeGatewayModel(_wanted, seen: _current);

      check(held.outcome).equals(HermesGatewayModelOutcome.confirm);
      check(held.current).equals(_current);
      check(held.warning)
          .equals('!!! EXPENSIVE MODEL WARNING !!!\n Input: \$30.00/M');
      check(rest.main).equals(_current);

      final confirmed = await service.changeGatewayModel(
        _wanted,
        seen: _current,
        confirmed: true,
      );
      check(confirmed.outcome).equals(HermesGatewayModelOutcome.made);
      check(rest.sets.map((s) => s['confirm_expensive_model']))
          .deepEquals([null, true]);

      // A confirmed pick held again is not asked about a third time.
      final (again, gateway, _) = _service();
      gateway
        ..holds = true
        ..setReply = {'ok': false, 'confirm_required': true};
      gateway.keeps = false;
      final refused = await again.changeGatewayModel(
        _wanted,
        seen: _current,
        confirmed: true,
      );
      check(refused.outcome).equals(HermesGatewayModelOutcome.refused);
      check(refused.reason).equals(HermesGatewayModelReason.rejected);
    });
  });

  test('no endpoint, key or gateway detail reaches a result, an error or a '
      'log, on any ending', () async {
    for (final status in [200, 503, 400, 502]) {
      final (service, rest, _) = _service();
      rest.setStatus = status;
      final change = await service.changeGatewayModel(_wanted, seen: _current);
      final model = await service.gatewayModel();
      final shown = [
        change.current,
        change.warning,
        change.notice,
        ...change.staleTasks,
        ...change.routedTools,
        for (final option in model.options) ...[option.choice, option.name],
      ].join(' ');
      check(because: '$status', shown)
        ..not((it) => it.contains(_endpoint))
        ..not((it) => it.contains(_secret));
    }
    check(logs.lines).isNotEmpty();
    check(logs.lines.join('\n'))
      ..not((it) => it.contains(_endpoint))
      ..not((it) => it.contains(_secret));
  });

  test('a default changed while the offers are read is refused unsent: the '
      'default is compared right before the change goes', () async {
    final (service, rest, socket) = _service();
    socket.onOptions = () => rest.main = const HermesModelChoice(
      provider: 'custom',
      model: 'changed-elsewhere',
    );

    final change = await service.changeGatewayModel(_wanted, seen: _current);

    check(change.reason).equals(HermesGatewayModelReason.changedElsewhere);
    check(change.current?.model).equals('changed-elsewhere');
    check(rest.sets).isEmpty();
  });

  test('offers with no list are a failed read, an empty list is none set '
      'up', () async {
    final (service, rest, socket) = _service();
    socket.optionsReply = {'error': 'busy'};
    await check(service.gatewayModel()).throws<FormatException>();
    final change = await service.changeGatewayModel(_wanted, seen: _current);
    check(change.reason).equals(HermesGatewayModelReason.failed);
    check(rest.sets).isEmpty();

    socket.optionsReply = {'providers': <Object?>[]};
    check((await service.gatewayModel()).options).isEmpty();
  });

  test('a 403 is a lock only when the gateway says the setting is locked, '
      'on a token sign-in and on a dashboard sign-in', () async {
    const lock = 'model.default is locked by the managed level';
    for (final (detail, reason) in [
      (lock, HermesGatewayModelReason.locked),
      ('profile_scope_mismatch', HermesGatewayModelReason.failed),
    ]) {
      final (service, rest, _) = _service();
      rest
        ..setStatus = 403
        ..setDetail = detail;
      final change = await service.changeGatewayModel(_wanted, seen: _current);
      check(because: detail, change.reason).equals(reason);
    }
    for (final (status, detail, reason) in [
      (403, lock, HermesGatewayModelReason.locked),
      (
        403,
        'Cookie-authenticated writes must come from this dashboard\'s own '
            'page.',
        HermesGatewayModelReason.failed,
      ),
      (401, 'Sign in again.', HermesGatewayModelReason.failed),
      (
        503,
        'Restart required: synthetic',
        HermesGatewayModelReason.restartRequired,
      ),
    ]) {
      final bridge = _Bridge()
        ..setStatus = status
        ..setDetail = detail;
      final socket = _Socket();
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
        ),
        // Status is read without the sign-in; everything else goes through
        // the bridge.
        dio: Dio()..httpClientAdapter = (_Rest()..authRequired = true),
        dashboardBridgeFactory: ({required root, required accessHeaders}) =>
            bridge,
        rpc: HermesDesktopRpcClient(
          channelFactory: (_, _, {httpClient}) => socket.channel,
        ),
        gatewayStartRetryDelays: const [Duration.zero],
      );
      addTearDown(() async {
        service.close();
        await socket.incoming.close();
      });

      final change = await service.changeGatewayModel(_wanted, seen: _current);

      check(because: '$status $detail', change.reason).equals(reason);
      check(because: '$status', bridge.sets).equals(1);
    }
  });

  test('gateway text is shown plain and bounded', () {
    check(cleanHermesGatewayText('a\tb\r\nC\u{1F600}'))
        .equals('a b \nC\u{1F600}');
    // A line Hermes wrapped mid-sentence is joined; paragraphs, indented
    // lines and one-fact lines stay apart.
    check(
      cleanHermesGatewayText(
        '!!! BANNER !!!\n\nSelecting it permits use of your\nprompts, and\n'
        '(without a suffix).\n\nSee here:\n  https://example.invalid/\n\n'
        'Input tokens: \$15.00\nOutput tokens: \$75.00',
      ),
    ).equals(
      '!!! BANNER !!!\n\nSelecting it permits use of your prompts, and '
      '(without a suffix).\n\nSee here:\n  https://example.invalid/\n\n'
      'Input tokens: \$15.00\nOutput tokens: \$75.00',
    );
    check(cleanHermesGatewayText('  \u0007 ')).isNull();
    check(cleanHermesGatewayText(42)).isNull();
    final long = cleanHermesGatewayText('\u{1F600}' * 2001)!;
    check(long.runes.length).equals(kHermesGatewayTextLimit);
    check(long).endsWith('\u{1F600}…');
  });
}
