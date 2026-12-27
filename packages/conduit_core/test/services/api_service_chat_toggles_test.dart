/// Pin and archive read a chat's current state before they change it. A
/// request refused because its server is set to Always use Tailscale fails
/// the toggle as that refusal (#1864), so the screen can say why, not as an
/// unknown state. So does one its server gave no answer to.
library;

import 'dart:io' show SocketException;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  late ApiService api;

  setUp(() {
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: WorkerManager(),
      authToken: 'session-a',
    );
    api.dio.httpClientAdapter = _Refusing();
  });

  tearDown(() => api.dispose());

  for (final (name, toggle) in <(String, Future<void> Function(ApiService))>[
    ('pin', (api) => api.pinConversation('chat-1', true)),
    ('unpin', (api) => api.pinConversation('chat-1', false)),
    ('archive', (api) => api.archiveConversation('chat-1', true)),
    ('unarchive', (api) => api.archiveConversation('chat-1', false)),
  ]) {
    test('$name refused for Tailscale fails as the refusal', () async {
      Object? failure;
      try {
        await toggle(api);
      } on Object catch (error) {
        failure = error;
      }
      check(failure).isNotNull();
      check(alwaysRefusalIn(failure)).isNotNull();
    });

    for (final (what, status, unanswered) in [
      ('while the server is away', null, true),
      ('while a proxy answers for a stopped server', 503, true),
      ('with a server that refuses it', 401, false),
    ]) {
      test(
        '$name $what fails ${unanswered ? '' : 'not '}as unanswered',
        () async {
          api.dio.httpClientAdapter = _Away(status);
          Object? failure;
          try {
            await toggle(api);
          } on Object catch (error) {
            failure = error;
          }
          check(failure).isNotNull();
          check(gotNoAnswer(failure!)).equals(unanswered);
        },
      );
    }
  }
}

/// Refuses every request as the router does for a server set to Always
/// while Tailscale is not connected.
final class _Refusing implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => throw const TailscaleRouteRefused(
    TailscaleRefusalReason.off,
    always: true,
  );

  @override
  void close({bool force = false}) {}
}

/// Answers every request with [status], or with none not at all.
final class _Away implements HttpClientAdapter {
  _Away(this.status);

  final int? status;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => switch (status) {
    final status? => ResponseBody.fromString('{"detail":"no"}', status),
    null => throw const SocketException('No route to host'),
  };

  @override
  void close({bool force = false}) {}
}
