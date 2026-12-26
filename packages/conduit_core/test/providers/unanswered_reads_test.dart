import 'dart:io' show HttpException, SocketException;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/unanswered_reads.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/prompts_service.dart';
import 'package:conduit_core/services/tools_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _server = Uri.parse('https://openwebui.example.com');
final _other = Uri.parse('https://other.example.com');

/// Answers every request with [answer].
final class _Adapter implements HttpClientAdapter {
  _Adapter(this.answer);

  ResponseBody Function(Uri uri) answer;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => answer(options.uri);

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(String body, {int status = 200}) => ResponseBody.fromString(
  body,
  status,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
  },
);

DioException _failure(
  DioExceptionType type, {
  int? status,
  Object? cause,
  Uri? server,
}) {
  final request = RequestOptions(
    baseUrl: '${server ?? _server}',
    path: '/api/v1/tools/',
  );
  return DioException(
    requestOptions: request,
    type: type,
    error: cause,
    response: status == null
        ? null
        : Response(requestOptions: request, statusCode: status),
  );
}

void main() {
  late int asked;
  late Object? fails;
  late ProviderContainer container;
  final list = FutureProvider<String>((ref) async {
    asked++;
    if (fails case final error?) throw error;
    return 'the list';
  });

  /// Runs [body] on fake time, once a read of [list] that nobody listens to
  /// failed with [error].
  void afterFailure(Object error, void Function(FakeAsync time) body) =>
      fakeAsync((time) {
        asked = 0;
        fails = error;
        final reads = UnansweredReads();
        container = ProviderContainer(
          observers: [reads],
          retry: (_, _) => null,
        );
        reads.readAgainIn(container);
        container.read(list);
        time.flushMicrotasks();
        check(asked).equals(1);
        check(container.read(list).hasError).isTrue();
        body(time);
        container.dispose();
        time.flushMicrotasks();
      });

  void answers(FakeAsync time, Uri server) {
    ConnectivityService.noteSuccessfulTraffic(server);
    time.flushMicrotasks();
  }

  for (final (name, error) in [
    ('no connection', _failure(DioExceptionType.connectionError)),
    ('no answer in time', _failure(DioExceptionType.receiveTimeout)),
    (
      'a connection cut off',
      _failure(
        DioExceptionType.unknown,
        cause: const HttpException('Connection closed'),
      ),
    ),
    (
      'a connection cut off, as the API client tells of it',
      _failure(
        DioExceptionType.unknown,
        cause: ApiError.unknown(
          originalError: _failure(
            DioExceptionType.unknown,
            cause: const HttpException('Connection closed'),
          ),
        ),
      ),
    ),
    (
      'a proxy whose server is away',
      _failure(DioExceptionType.badResponse, status: 502),
    ),
    (
      'an API error for want of a connection',
      ApiError.network(
        originalError: _failure(DioExceptionType.connectionError),
      ),
    ),
    ('an API error for want of time', const ApiError.timeout()),
  ]) {
    test('a read that failed for $name is made once more when its server '
        'answers', () {
      afterFailure(error, (time) {
        fails = null;
        time.elapse(const Duration(minutes: 1));
        check(asked).equals(1);
        answers(time, _server);
        answers(time, _server);
        check(asked).equals(2);
        check(container.read(list).value).equals('the list');
      });
    });
  }

  for (final (name, error) in [
    for (final status in [401, 403, 404, 500])
      ('$status', _failure(DioExceptionType.badResponse, status: status)),
    (
      'an answer nobody can read',
      _failure(
        DioExceptionType.unknown,
        cause: const FormatException('no list'),
      ),
    ),
  ]) {
    test('a read the server answered with $name is not made again', () {
      afterFailure(error, (time) {
        answers(time, _server);
        time.elapse(const Duration(hours: 1));
        answers(time, _server);
        check(asked).equals(1);
      });
    });
  }

  test("another server's answer makes no read again", () {
    afterFailure(_failure(DioExceptionType.connectionError), (time) {
      answers(time, _other);
      check(asked).equals(1);
      answers(time, _server);
      check(asked).equals(2);
    });
  });

  test('another server at the same host makes no read again', () {
    final server = _server.replace(path: '/home');
    final failure = _failure(DioExceptionType.connectionError, server: server);
    afterFailure(failure, (time) {
      answers(time, _server.replace(path: '/work'));
      answers(time, _server.replace(path: '/homes'));
      check(asked).equals(1);
      answers(time, _server.replace(path: '/home/'));
      check(asked).equals(2);
    });
  });

  test('a read that gets no answer again waits, however often its server '
      'answers others', () {
    afterFailure(_failure(DioExceptionType.connectionError), (time) {
      for (var second = 0; second < 290; second++) {
        answers(time, _server);
        time.elapse(const Duration(seconds: 1));
      }
      check(asked).equals(2);
      time.elapse(const Duration(seconds: 10));
      answers(time, _server);
      check(asked).equals(3);
    });
  });

  group("through the server's own client,", () {
    ResponseBody there(Uri uri) =>
        _json(uri.path.endsWith('/permissions') ? '{}' : '[]');

    /// Reads [list] from the server saved as [url], which answers with
    /// [away] at first and with [back] after that, and expects it to be there
    /// once the server has answered something else.
    Future<void> comesBack(
      String url,
      ResponseBody Function(Uri uri) away,
      Future<List<Object>> Function(ApiService api) read, {
      ResponseBody Function(Uri uri)? back,
    }) async {
      final adapter = _Adapter(away);
      final api = ApiService(
        serverConfig: ServerConfig(id: 'home', name: 'Home', url: url),
        workerManager: WorkerManager(),
        authToken: 'token',
      );
      api.dio.httpClientAdapter = adapter;
      addTearDown(api.dispose);
      final reads = UnansweredReads();
      final container = ProviderContainer(
        observers: [reads],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      reads.readAgainIn(container);
      final list = FutureProvider<List<Object>>((_) => read(api));
      await check(container.read(list.future)).throws<Object>();
      adapter.answer = back ?? there;
      check(container.read(list).hasError).isTrue();
      await api.getUserPermissions();
      // A read that is redirected takes more than one.
      for (var turn = 0; turn < 20 && !container.read(list).hasValue; turn++) {
        await pumpEventQueue();
      }
      check(container.read(list).value).isNotNull().isEmpty();
    }

    final lists = <String, Future<List<Object>> Function(ApiService api)>{
      'tools': (api) => ToolsService(api).getTools(),
      'prompts': (api) => PromptsService(api).getPrompts(),
    };
    for (final MapEntry(key: name, value: read) in lists.entries) {
      for (final status in [502, 503, 504]) {
        test('$name come back after a proxy answered $status', () async {
          await comesBack(
            '$_server',
            (_) => _json('{"detail":"away"}', status: status),
            read,
          );
        });
      }
    }

    test('a list comes back whose server, saved with http, sends on to '
        'https', () async {
      ResponseBody Function(Uri uri) through(
        ResponseBody Function(Uri uri) answer,
      ) =>
          (uri) => uri.isScheme('https')
          ? answer(uri)
          : ResponseBody.fromString(
              '',
              301,
              headers: {
                'location': ['${uri.replace(scheme: 'https')}'],
              },
            );
      await comesBack(
        'http://openwebui.example.com',
        through((_) => throw const SocketException('No route to host')),
        (api) => api.getTools(),
        back: through(there),
      );
    });
  });
}
