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
  _NoNotes()
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://chat.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final asked = <String>[];

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    asked.add(id);
    final request = RequestOptions(path: '/api/v1/notes/$id');
    throw DioException(
      requestOptions: request,
      type: DioExceptionType.badResponse,
      response: Response<Object?>(requestOptions: request, statusCode: 404),
    );
  }
}

void main() {
  test('a note gone from the server is told at once, and asked for once', () {
    fakeAsync((async) {
      final api = _NoNotes();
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
      Object? told;
      unawaited(
        container
            .read(provider.future)
            .then<void>((_) {}, onError: (Object error) => told = error),
      );

      async.flushMicrotasks();
      check(told).isA<DioException>();
      check(container.read(provider).isLoading).isFalse();

      async.elapse(const Duration(minutes: 2));
      check(api.asked).deepEquals(['gone-note']);
      subscription.close();
      container.dispose();
      api.dispose();
    });
  });
}
