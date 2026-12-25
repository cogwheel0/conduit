import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:dio/dio.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final class _FakeWsChannel with StreamChannelMixin<dynamic> implements WebSocketChannel {
  _FakeWsChannel(this._incoming, this._outgoing);

  final StreamController<dynamic> _incoming;
  final StreamController<dynamic> _outgoing;

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  WebSocketSink get sink => _FakeWsSink(_outgoing);

  @override
  Future<void> get ready => Future<void>.value();

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;
}

final class _FakeWsSink implements WebSocketSink {
  _FakeWsSink(this._controller);

  final StreamController<dynamic> _controller;

  @override
  void add(dynamic data) => _controller.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _controller.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<dynamic> stream) => _controller.addStream(stream);

  @override
  Future<void> close([int? closeCode, String? closeReason]) => _controller.close();

  @override
  Future<void> get done => _controller.done;
}

final class _StatusOkAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'auth_required': false, 'gateway_running': true}),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

/// A gateway that answers every call, and `session.resume` as told.
HermesDesktopApiService scriptedBotGateway({
  Map<String, Object?>? resumeError,
  bool closeOnResume = false,
}) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = _StatusOkAdapter(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) {
        final incoming = StreamController<dynamic>.broadcast();
        final outgoing = StreamController<dynamic>();
        outgoing.stream.listen((raw) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final id = frame['id'];
          final method = frame['method'];
          if (id == null) return;
          if (method == 'session.resume') {
            if (closeOnResume) {
              unawaited(incoming.close());
              return;
            }
            if (resumeError != null) {
              incoming.add(
                jsonEncode({'jsonrpc': '2.0', 'id': id, 'error': resumeError}),
              );
              return;
            }
          }
          incoming.add(
            jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': const {}}),
          );
        });
        scheduleMicrotask(() {
          if (!incoming.isClosed) {
            incoming.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'method': 'event',
                'params': {
                  'type': 'gateway.ready',
                  'payload': {'session_authority': true},
                },
              }),
            );
          }
        });
        return _FakeWsChannel(incoming, outgoing);
      },
    ),
  );
  addTearDown(service.close);
  return service;
}
