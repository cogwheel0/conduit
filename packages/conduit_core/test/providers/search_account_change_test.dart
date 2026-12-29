import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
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
}
