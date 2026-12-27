import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _NoNotes extends ApiService {
  _NoNotes(this.answers)
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://chat.example.test',
        ),
        workerManager: WorkerManager(),
      );

  /// The status of each answer, null for a connection that dropped; the last
  /// one stands for all after it.
  final List<int?> answers;
  int asked = 0;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    final status = answers[asked < answers.length ? asked : answers.length - 1];
    asked++;
    final request = RequestOptions(path: '/api/v1/notes/$id');
    throw DioException(
      requestOptions: request,
      type: status == null
          ? DioExceptionType.unknown
          : DioExceptionType.badResponse,
      response: status == null
          ? null
          : Response<Object?>(requestOptions: request, statusCode: status),
    );
  }
}

void main() {
  /// Opens a note the server gives [answers] for: what is told, how often it
  /// was asked for and after how long, and that nothing is asked after that.
  ({int? status, int asked, Duration after}) opened(List<int?> answers) {
    late ({int? status, int asked, Duration after}) result;
    fakeAsync((async) {
      final api = _NoNotes(answers);
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => null),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'ada',
              username: 'ada',
              email: 'ada@example.test',
              role: 'user',
            ),
          ),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      final provider = noteByIdProvider('gone-note');
      final subscription = container.listen(provider, (_, _) {});
      (Object, Duration)? told;
      unawaited(
        container
            .read(provider.future)
            .then<void>(
              (_) {},
              onError: (Object error) => told = (error, async.elapsed),
            ),
      );

      async.elapse(const Duration(minutes: 2));
      final (error, after) = told!;
      check(container.read(provider).isLoading).isFalse();
      result = (
        status: (error as DioException).response?.statusCode,
        asked: api.asked,
        after: after,
      );
      subscription.close();
      container.dispose();
      api.dispose();
    });
    return result;
  }

  test('an answer is told at once, and nothing is asked again', () {
    for (final status in [404, 403, 500, 502]) {
      check(opened([status]))
          .equals((status: status, asked: 1, after: Duration.zero));
    }
  });

  test('a dropped connection is tried again, twice at most', () {
    check(
      opened([null, 404]),
    ).equals((status: 404, asked: 2, after: const Duration(milliseconds: 200)));
    check(opened([null])).equals((
      status: null,
      asked: 3,
      after: const Duration(milliseconds: 600),
    ));
  });
}
