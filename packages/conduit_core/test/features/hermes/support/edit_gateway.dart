import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:typed_data';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final class _Channel extends Mock implements WebSocketChannel {}

final class _Sink extends Mock implements WebSocketSink {}

final class GatewayRefusal implements Exception {
  const GatewayRefusal(this.code, this.message, [this.data]);

  final int code;
  final String message;
  final Map<String, Object?>? data;
}

/// A gateway socket: the legacy wire, or a session authority's canonical
/// wire when [authority]. Every request is recorded with its params.
final class EditGateway {
  EditGateway({this.authority = false}) {
    when(() => channel.ready).thenAnswer((_) async {
      if (isGone) throw const SocketException('Connection refused');
      if (refusesToConnect case final error?) throw error;
    });
    when(() => channel.stream).thenAnswer((_) {
      if (isGone) return incoming.stream;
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
      sent.add(frame);
      final id = frame['id'];
      final method = frame['method'];
      if (id == null || method is! String) return;
      final params = Map<String, dynamic>.from(
        (frame['params'] as Map?) ?? const {},
      );
      Object? result;
      try {
        result = (handler?.call(method, params)) ?? _answer(method, params);
      } on GatewayRefusal catch (refusal) {
        scheduleMicrotask(
          () => incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'error': {
                'code': refusal.code,
                'message': refusal.message,
                'data': ?refusal.data,
              },
            }),
          ),
        );
        return;
      }
      // Its socket went as this was heard.
      if (isGone) return;
      void answer() => incoming.add(
        jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      );
      final held = method == 'prompt.submit' ? holdSubmit : holds[method];
      if (held != null) {
        unawaited(held.future.then((_) => answer()));
        return;
      }
      scheduleMicrotask(answer);
    });
  }

  final bool authority;

  /// Nothing listens there any more: [leave].
  bool isGone = false;

  /// What the next socket is refused with, of a gateway that is there.
  Object? refusesToConnect;

  /// Its socket closes, and no other is made. What it stored can't be read either,
  /// unless [history] can.
  void leave({bool history = false}) {
    isGone = true;
    rest!.isGone = !history;
    unawaited(incoming.close());
  }

  void comeBack() {
    incoming = StreamController<dynamic>.broadcast();
    isGone = false;
    rest!.isGone = false;
  }
  final channel = _Channel();
  final sink = _Sink();
  var incoming = StreamController<dynamic>.broadcast();
  final sent = <Map<String, dynamic>>[];

  /// When set, `prompt.submit` is answered only once it completes.
  Completer<void>? holdSubmit;

  /// The same for other requests, by their method.
  final holds = <String, Completer<void>>{};

  /// Answers a request in place of the defaults; null falls back to them.
  Object? Function(String method, Map<String, dynamic> params)? handler;

  /// The stored transcript an undo shortens, as Hermes does.
  StoredTranscript? rest;

  Object? _answer(String method, Map<String, dynamic> params) {
    switch (method) {
      case 'session.resume':
        final stored = params['session_id'] ?? 'stored-1';
        return {
          'session_id': stored == 'stored-1' ? 'rt-1' : 'rt-$stored',
          'stored_session_id': stored,
          'running': false,
          if (authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
          },
        };
      case 'prompt.submit':
        return authority ? {'admission_id': 'adm-1'} : {'status': 'streaming'};
      case 'session.mutate':
        return {
          'revision': 6,
          'rewound_count': 2,
          if (params['operation'] == 'branch')
            'branched_session_id': 'stored-2',
        };
      case 'session.branch':
        return {
          'session_id': 'rt-2',
          'stored_session_id': 'stored-2',
          'title': 'Synthetic picnic (branch)',
        };
      case 'session.undo':
        final stored = rest;
        final last =
            stored?.transcript.lastIndexWhere((row) => row['role'] == 'user') ??
            -1;
        if (stored == null || last < 0) return {'removed': 2};
        final removed = stored.transcript.length - last;
        stored.transcript = stored.transcript.take(last).toList();
        return {'removed': removed};
      case 'config.get':
        return {'value': 'medium'};
    }
    return const <String, Object?>{};
  }

  /// Ends the turn on [session] as Hermes does, with the rows it stored
  /// for it when [receipt] is given (`persisted_turn`).
  void finishTurn({Map<String, Object?>? receipt}) {
    for (final (type, payload) in [
      ('message.start', <String, Object?>{}),
      (
        'message.complete',
        {'text': 'Synthetic reply.', 'persisted_turn': ?receipt},
      ),
      ('session.info', {'running': false}),
    ]) {
      incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': type,
            'session_id': 'rt-1',
            'payload': payload,
            if (authority) 'admission_id': 'adm-1',
          },
        }),
      );
    }
  }

  List<Map<String, dynamic>> calls(String method) => [
    for (final frame in sent)
      if (frame['method'] == method)
        Map<String, dynamic>.from(frame['params'] as Map),
  ];

  List<String> get methods => [
    for (final frame in sent)
      if (frame['id'] != null) frame['method'] as String,
  ];
}

/// Serves `/api/status` and the stored session's transcript ([others] for
/// other sessions).
final class StoredTranscript implements HttpClientAdapter {
  StoredTranscript(this.transcript);

  List<Map<String, Object?>> transcript;
  final others = <String, List<Map<String, Object?>>>{};

  /// When set, the next transcript read waits for it.
  Completer<void>? hold;

  /// Whether the transcript can't be read.
  bool fails = false;
  int failsWith = 502;

  /// Whether nothing listens there.
  bool isGone = false;

  /// Called with each request's path before it is answered.
  void Function(String path)? onRequest;

  /// Each request as `METHOD /path`, in order.
  final requests = <String>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');
    onRequest?.call(path);
    if (isGone) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'Connection refused',
        error: const SocketException('Connection refused'),
      );
    }
    final other = RegExp(r'^/api/sessions/([^/]+)/messages$').firstMatch(path);
    final Object body;
    if (path == '/api/status') {
      body = {'auth_required': false, 'gateway_running': true};
    } else if (path == '/api/sessions/stored-1/messages') {
      final held = hold;
      hold = null;
      await held?.future;
      if (fails) return ResponseBody.fromString('{}', failsWith);
      final offset = int.parse(options.uri.queryParameters['offset'] ?? '0');
      body = {'messages': transcript.skip(offset).toList()};
    } else if (other != null && others.containsKey(other.group(1))) {
      final offset = int.parse(options.uri.queryParameters['offset'] ?? '0');
      body = {'messages': others[other.group(1)]!.skip(offset).toList()};
    } else {
      body = <String, Object?>{};
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

HermesDesktopApiService desktopGatewayService(
  EditGateway gateway,
  StoredTranscript rest, {
  HermesModelSwitchPrompt? confirmModelSwitch,
}) {
  final service = HermesDesktopApiService(
    confirmModelSwitch: confirmModelSwitch,
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(
        legacyToken: 'session-token',
      ),
    ),
    dio: Dio()..httpClientAdapter = rest,
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => gateway.channel,
    ),
    gatewayStartRetryDelays: const [Duration.zero],
  );
  gateway.rest = rest;
  addTearDown(() async {
    service.close();
    await gateway.incoming.close();
  });
  return service;
}
