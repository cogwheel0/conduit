import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// One account's server, keeping the words it is asked for.
final class _Api extends ApiService {
  _Api(String id)
    : super(
        serverConfig: ServerConfig(
          id: id,
          name: id,
          url: 'https://$id.example',
        ),
        workerManager: WorkerManager(),
      );

  final asked = <String?>[];

  @override
  Future<List<Conversation>> searchChats({
    String? query,
    String? userId,
    String? model,
    String? tag,
    String? folderId,
    DateTime? fromDate,
    DateTime? toDate,
    bool? pinned,
    bool? archived,
    int? limit,
    int? offset,
    String? sortBy,
    String? sortOrder,
  }) async {
    asked.add(query);
    return const [];
  }
}

final _inUse = NotifierProvider<_InUse, _Api>(_InUse.new);

final class _InUse extends Notifier<_Api> {
  @override
  _Api build() => _harbour;
  void use(_Api api) => state = api;
}

late _Api _harbour;

void main() {
  test(
    "words typed in one account never reach another account's server",
    () async {
      _harbour = _Api('harbour');
      final orchard = _Api('orchard');
      final server = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(server.close);
      addTearDown(device.close);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          appDatabaseProvider.overrideWithValue(server),
          directLocalDatabaseProvider.overrideWithValue(device),
          apiServiceProvider.overrideWith((ref) => ref.watch(_inUse)),
        ],
      );
      addTearDown(container.dispose);
      final provider = serverSearchProvider('low tide');

      final shown = container.listen(provider, (_, _) {});
      await container.read(provider.future);
      check(_harbour.asked).first.equals('low tide');
      // The same account's client made anew is asked again.
      final renewed = _Api('harbour');
      container.read(_inUse.notifier).use(renewed);
      await container.read(provider.future);
      check(renewed.asked).first.equals('low tide');

      container.read(_inUse.notifier).use(orchard);
      check(await container.read(provider.future)).isEmpty();
      container.invalidate(provider);
      await container.read(provider.future);
      check(orchard.asked).isEmpty();

      // Typed there, they are asked for there.
      shown.close();
      await pumpEventQueue();
      container.listen(provider, (_, _) {});
      await container.read(provider.future);
      check(orchard.asked).first.equals('low tide');
    },
  );

  // An account that settles while a search is up: the field empties where the
  // account it was typed in was another, or none, and only there.
  for (final saved in [true, false]) {
    test(
      'a search typed before the account ${saved ? 'was read' : 'came'} is '
      '${saved ? 'asked of it' : 'not asked of it, and its field empties'}',
      () async {
        _harbour = _Api('harbour');
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        addTearDown(PreferencesStore.debugReset);
        if (saved) {
          await PreferencesStore.put(PreferenceKeys.activeServerId, 'harbour');
        }
        final server = AppDatabase(NativeDatabase.memory());
        final device = AppDatabase(NativeDatabase.memory());
        addTearDown(server.close);
        addTearDown(device.close);
        final read = Completer<ServerConfig?>();
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            appDatabaseProvider.overrideWithValue(server),
            directLocalDatabaseProvider.overrideWithValue(device),
            activeServerProvider.overrideWith((_) => read.future),
            // Made once the server is known, as the app's own.
            apiServiceProvider.overrideWith(
              (ref) => ref.watch(activeServerProvider).value == null
                  ? null
                  : _harbour,
            ),
          ],
        );
        addTearDown(container.dispose);
        var empties = 0;
        container.listen(primaryAccountProvider, (_, _) => empties++);
        final provider = serverSearchProvider('low tide');
        container.listen(provider, (_, _) {});
        await container.read(provider.future);
        check(_harbour.asked).isEmpty();

        read.complete(_harbour.serverConfig);
        await pumpEventQueue();
        await container.read(provider.future);
        check(empties).equals(saved ? 0 : 1);
        check(_harbour.asked.isNotEmpty).equals(saved);
      },
    );
  }
}
