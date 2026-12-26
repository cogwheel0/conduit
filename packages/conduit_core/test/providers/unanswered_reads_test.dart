import 'dart:io' show HttpException;

import 'package:checks/checks.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/providers/unanswered_reads.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _server = Uri.parse('https://openwebui.example.com');
final _other = Uri.parse('https://other.example.com');

DioException _failure(DioExceptionType type, {int? status, Object? cause}) {
  final request = RequestOptions(baseUrl: '$_server', path: '/api/v1/tools/');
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
}
