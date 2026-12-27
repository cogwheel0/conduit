import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Value<T> extends Notifier<T> {
  _Value(this._initial);

  final T _initial;

  @override
  T build() => _initial;

  void set(T value) => state = value;
}

final class _Engine extends SyncEngine {
  _Engine(this.drains);

  final List<String> drains;

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    drains.add('pull');
    return null;
  }

  @override
  Future<void> drainOutbox() async => drains.add('waiting');

  @override
  Future<void> drainNow() async => drains.add('now');
}

void main() {
  test('another address sends what waited before it pulls, and so does a '
      'sign-in after the session ended, once', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    SyncApiClient client() => FakeSyncApiClient(FakeOpenWebUiServer());
    final signedIn = NotifierProvider<_Value<bool>, bool>(() => _Value(true));
    final inUse = NotifierProvider<_Value<SyncApiClient?>, SyncApiClient?>(
      () => _Value(client()),
    );
    final drains = <String>[];
    final container = ProviderContainer(
      overrides: [
        isAuthenticatedProvider2.overrideWith((ref) => ref.watch(signedIn)),
        appDatabaseProvider.overrideWithValue(db),
        syncApiClientProvider.overrideWith((ref) => ref.watch(inUse)),
        syncEngineProvider.overrideWith(() => _Engine(drains)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(syncTriggersProvider, (_, _) {});
    await pumpEventQueue();
    check(drains).deepEquals(['pull']);

    // Another address of the same account.
    container.read(inUse.notifier).set(client());
    await pumpEventQueue();
    check(drains).deepEquals(['pull', 'waiting', 'pull']);
    drains.clear();

    container.read(signedIn.notifier).set(false);
    container.read(inUse.notifier).set(null);
    await pumpEventQueue();
    container.read(signedIn.notifier).set(true);
    await pumpEventQueue();
    check(drains).isEmpty();

    container.read(inUse.notifier).set(client());
    await pumpEventQueue();
    check(drains).deepEquals(['now', 'pull']);
  });
}
