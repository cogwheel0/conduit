@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/chats_service_fakes.dart';

/// Counts the reads of what the account may do.
final class _RightsApi extends ApiService {
  _RightsApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'garden',
          name: 'Garden',
          url: 'https://garden.invalid',
        ),
        workerManager: WorkerManager(),
      );

  var reads = 0;

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    reads++;
    return const {};
  }
}

void main() {
  test('what the account may do is read again when asked for what is new, and '
      'with a window\'s list only a while after the last time', () {
    fakeAsync((async) {
      final api = _RightsApi();
      final signedIn = ProviderContainer(
        overrides: [
          syncEngineProvider.overrideWith(
            () => PullCountingEngine()..reachable = true,
          ),
          apiServiceProvider.overrideWithValue(api),
          conversationsProvider.overrideWith(ListedConversations.new),
          foldersProvider.overrideWith(NoFolders.new),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      final chats = ChatsService(signedIn, now: () => clock.now());
      signedIn.listen(userPermissionsProvider, (_, _) {});
      async.flushMicrotasks();
      check(api.reads).equals(1);

      void after(Duration wait, Future<Object?> Function() ask) {
        async.elapse(wait);
        unawaited(ask());
        async.elapse(const Duration(seconds: 1));
      }

      after(const Duration(minutes: 1), chats.list);
      check(api.reads).equals(1);
      after(Duration.zero, chats.refresh);
      check(api.reads).equals(2);
      after(const Duration(minutes: 3), chats.list);
      check(api.reads).equals(3);
      after(Duration.zero, chats.list);
      check(api.reads).equals(3);
      signedIn.dispose();
      async.flushMicrotasks();
    });
  });
}
