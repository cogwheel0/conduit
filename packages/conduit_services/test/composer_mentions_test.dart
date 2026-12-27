import 'dart:typed_data';

import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('a search for people and channels fails when nothing was found and one '
      'could not be asked', () async {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'tide',
        name: 'Tide server',
        url: 'https://tide.invalid',
      ),
      workerManager: WorkerManager(),
    );
    final server = _Mentions();
    api.dio.interceptors.clear();
    api.dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [apiServiceProvider.overrideWithValue(api)],
    );
    addTearDown(container.dispose);
    final composer = ComposerService(container);
    server.people = 500;
    await expectLater(composer.mentions('ti'), throwsA(isA<DioException>()));
    // The account may not search people: the server's answer.
    for (final status in [401, 403]) {
      server.people = status;
      expect(await composer.mentions('ti'), const MentionList());
    }
    server
      ..people = 401
      ..sessionEnded = true;
    await expectLater(composer.mentions('ti'), throwsA(isA<DioException>()));
    server
      ..people = 500
      ..channel = 'tides';
    expect((await composer.mentions('ti')).channels.single.name, 'tides');
  });
}

/// Answers the two searches behind `@`: people with the status [people], and
/// the one [channel] there is, if any. It takes the session until
/// [sessionEnded].
final class _Mentions implements HttpClientAdapter {
  int people = 200;
  String? channel;
  bool sessionEnded = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final search = options.uri.path.contains('/users/');
    final session = options.uri.path.contains('/auths');
    final status = search
        ? people
        : session && sessionEnded
        ? 401
        : 200;
    return ResponseBody.fromString(
      const {401, 403}.contains(status)
          ? '{"detail":"401 Unauthorized"}'
          : search
          ? '{"users":[],"total":0}'
          : session
          ? '{"id":"u1"}'
          : channel == null
          ? '[]'
          : '[{"id":"c1","name":"$channel"}]',
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
