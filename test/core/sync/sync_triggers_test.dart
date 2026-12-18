/// CDT-RFC-001 §7.6 trigger-wiring tests: the once-only app-start gate, the
/// auth and connectivity edge triggers, the foreground/background lifecycle
/// observer with its periodic timer, and the offline skip inside the
/// periodic tick. The debounce/coalescing funnel itself is covered by
/// sync_engine_test.dart; here the engine is replaced with a recorder so
/// each trigger firing is observable directly.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReadyProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit/platform/flutter_app_lifecycle.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit_core/testing.dart';

/// Externally mutable provider value, so `ref.listen`ers inside
/// [SyncTriggers] observe edges without recreating the notifier.
class _MutableValue<T> extends Notifier<T> {
  _MutableValue(this.initial);

  final T initial;

  @override
  T build() => initial;

  void set(T value) => state = value;
}

final _authProvider = NotifierProvider<_MutableValue<bool>, bool>(
  () => _MutableValue<bool>(false),
);
final _onlineProvider = NotifierProvider<_MutableValue<bool>, bool>(
  () => _MutableValue<bool>(true),
);
final _tailscaleReady = NotifierProvider<_MutableValue<bool>, bool>(
  () => _MutableValue<bool>(false),
);
final _dbProvider = NotifierProvider<_MutableValue<AppDatabase?>, AppDatabase?>(
  () => _MutableValue<AppDatabase?>(null),
);
final _clientProvider =
    NotifierProvider<_MutableValue<SyncApiClient?>, SyncApiClient?>(
      () => _MutableValue<SyncApiClient?>(null),
    );

/// Replaces the real engine: records every trigger reason, runs no cycle.
/// Recreated (with the same shared list) whenever its watched dependencies
/// flap, exactly like the production engine.
class _RecordingSyncEngine extends SyncEngine {
  _RecordingSyncEngine(this.pulls, this.drains);

  final List<String> pulls;
  final List<String> drains;

  @override
  Future<PullResult?> requestPull({required String reason}) {
    pulls.add(reason);
    return Future.value(null);
  }

  @override
  Future<void> drainNow() async {
    drains.add('now');
  }

  @override
  Future<void> drainOutbox() async {
    drains.add('outbox');
  }
}

/// Another account's sync standing in as the primary one.
final class _RecordingPrimarySync implements PrimarySync {
  _RecordingPrimarySync(this.pulls, this.drains);

  final List<String> pulls;
  final List<String> drains;

  @override
  bool get canSync => true;

  @override
  Future<PullResult?> requestPull({required String reason}) {
    pulls.add('primary:$reason');
    return Future.value(null);
  }

  @override
  Future<void> drainNow() async => drains.add('primary:now');

  @override
  Future<void> drainOutbox() async => drains.add('primary:outbox');

  @override
  Future<void> reconcileNow() async {}

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late FakeSyncApiClient client;
  late List<String> pulls;
  late List<String> drains;
  // The real adapter, not a fake: these tests drive lifecycle through
  // `binding.handleAppLifecycleStateChanged`, so using the production port
  // keeps them end-to-end and covers the adapter's mapping too.
  late FlutterAppLifecycle lifecycle;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    client = FakeSyncApiClient(FakeOpenWebUiServer());
    pulls = <String>[];
    drains = <String>[];
    lifecycle = FlutterAppLifecycle();
  });

  tearDown(() async {
    lifecycle.dispose();
    await db.close();
  });

  /// Keeps the redirected readiness providers materialized for the container's
  /// lifetime. Without an active subscriber, a provider overridden as
  /// `(ref) => ref.watch(_mutable)` is recomputed lazily and `ref.listen`ers
  /// inside [SyncTriggers] never observe the edge — whereas in production the
  /// UI watches auth/online and the conversation list watches the database, so
  /// those providers stay live. This mirrors that.
  void materializeReadiness(ProviderContainer container) {
    container.listen(isAuthenticatedProvider2, (_, _) {});
    container.listen(isOnlineProvider, (_, _) {});
    container.listen(appDatabaseProvider, (_, _) {});
    container.listen(syncApiClientProvider, (_, _) {});
    container.listen(tailscaleReadyProvider, (_, _) {});
  }

  ProviderContainer makeContainer({bool autoDispose = true}) {
    final container = ProviderContainer(
      overrides: [
        appLifecycleProvider.overrideWithValue(lifecycle),
        isAuthenticatedProvider2.overrideWith(
          (ref) => ref.watch(_authProvider),
        ),
        isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
        appDatabaseProvider.overrideWith((ref) => ref.watch(_dbProvider)),
        syncApiClientProvider.overrideWith((ref) => ref.watch(_clientProvider)),
        syncEngineProvider.overrideWith(
          () => _RecordingSyncEngine(pulls, drains),
        ),
        tailscaleReadyProvider.overrideWith(
          (ref) => ref.watch(_tailscaleReady),
        ),
      ],
    );
    if (autoDispose) {
      addTearDown(container.dispose);
    }
    materializeReadiness(container);
    return container;
  }

  Future<void> flushMicrotasks([int count = 3]) async {
    for (var i = 0; i < count; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  int countOf(String reason) => pulls.where((r) => r == reason).length;

  group('app-start gate', () {
    test('start fires exactly once when (auth, db, client) become ready and '
        'never again while dependencies flap', () async {
      final container = makeContainer();
      container.read(syncTriggersProvider);
      await flushMicrotasks();
      check(pulls).isEmpty();

      // Partial readiness never fires.
      container.read(_dbProvider.notifier).set(db);
      await flushMicrotasks();
      container.read(_clientProvider.notifier).set(client);
      await flushMicrotasks();
      check(countOf('start')).equals(0);

      // Final dependency arrives: one start (plus the auth edge trigger).
      container.read(_authProvider.notifier).set(true);
      await flushMicrotasks();
      check(countOf('start')).equals(1);
      check(countOf('auth')).equals(1);

      // Flap every dependency; the once-only gate must hold.
      container.read(_dbProvider.notifier).set(null);
      await flushMicrotasks();
      container.read(_dbProvider.notifier).set(db);
      await flushMicrotasks();
      container.read(_clientProvider.notifier).set(null);
      await flushMicrotasks();
      container.read(_clientProvider.notifier).set(client);
      await flushMicrotasks();
      container.read(_authProvider.notifier).set(false);
      await flushMicrotasks();
      container.read(_authProvider.notifier).set(true);
      await flushMicrotasks();

      check(countOf('start')).equals(1);
      // The auth false->true edge legitimately fired a second time.
      check(countOf('auth')).equals(2);
    });

    test('start pull is submitted before immediate disposal can skip it', () {
      final container = makeContainer(autoDispose: false);
      container.read(_authProvider.notifier).set(true);
      container.read(_dbProvider.notifier).set(db);
      container.read(_clientProvider.notifier).set(client);

      container.read(syncTriggersProvider);
      container.dispose();

      check(countOf('start')).equals(1);
    });

    test(
      'start fires again when the ready database/client pair changes',
      () async {
        final container = makeContainer();
        container.read(_authProvider.notifier).set(true);
        container.read(_dbProvider.notifier).set(db);
        container.read(_clientProvider.notifier).set(client);
        container.read(syncTriggersProvider);
        await flushMicrotasks();
        check(countOf('start')).equals(1);

        final db2 = AppDatabase(NativeDatabase.memory());
        addTearDown(db2.close);
        final client2 = FakeSyncApiClient(FakeOpenWebUiServer());

        container.read(_dbProvider.notifier).set(db2);
        container.read(_clientProvider.notifier).set(client2);
        await flushMicrotasks();

        check(countOf('start')).equals(2);

        // Re-emitting the same ready pair does not refire.
        container.read(_dbProvider.notifier).set(db2);
        container.read(_clientProvider.notifier).set(client2);
        await flushMicrotasks();
        check(countOf('start')).equals(2);
      },
    );

    test(
      'post-certification pull waits for auth, database, and client readiness',
      () async {
        final container = makeContainer();
        final triggers = container.read(syncTriggersProvider.notifier);

        triggers.requestPostCertificationSync();
        await flushMicrotasks();
        check(pulls).isEmpty();

        container.read(_authProvider.notifier).set(true);
        await flushMicrotasks();
        container.read(_clientProvider.notifier).set(client);
        await flushMicrotasks();
        check(pulls).isEmpty();

        container.read(_dbProvider.notifier).set(db);
        await flushMicrotasks();

        check(pulls).deepEquals(<String>['account-certified']);
        check(countOf('start')).equals(0);
      },
    );

    test(
      'post-certification request does not duplicate a start for the same pair',
      () async {
        final container = makeContainer();
        container.read(_authProvider.notifier).set(true);
        container.read(_dbProvider.notifier).set(db);
        container.read(_clientProvider.notifier).set(client);
        final triggers = container.read(syncTriggersProvider.notifier);
        await flushMicrotasks();
        check(pulls).deepEquals(<String>['start']);

        triggers.requestPostCertificationSync();
        await flushMicrotasks();

        check(pulls).deepEquals(<String>['start']);
      },
    );
  });

  group('connectivity edge', () {
    test(
      'offline->online fires exactly one pull; going offline fires none',
      () async {
        final container = makeContainer();
        container.read(_authProvider.notifier).set(true);
        container.read(_dbProvider.notifier).set(db);
        container.read(_clientProvider.notifier).set(client);
        container.read(syncTriggersProvider);
        await flushMicrotasks();
        pulls.clear();

        container.read(_onlineProvider.notifier).set(false);
        await flushMicrotasks();
        check(countOf('online')).equals(0);

        container.read(_onlineProvider.notifier).set(true);
        await flushMicrotasks();
        check(countOf('online')).equals(1);
        check(pulls).deepEquals(['online']);
      },
    );
  });

  // #1860: a send refused while inbuilt Tailscale was not ready waits in the
  // outbox; the node becoming ready sends it, once.
  group('Tailscale ready edge', () {
    test('becoming ready fires one pull and one drain; losing it fires '
        'none', () async {
      final container = makeContainer();
      container.read(_authProvider.notifier).set(true);
      container.read(_dbProvider.notifier).set(db);
      container.read(_clientProvider.notifier).set(client);
      container.read(syncTriggersProvider);
      await flushMicrotasks();
      pulls.clear();
      drains.clear();

      container.read(_tailscaleReady.notifier).set(true);
      await flushMicrotasks();
      check(pulls).deepEquals(['tailscale-ready']);
      check(drains).deepEquals(['now']);

      container.read(_tailscaleReady.notifier).set(false);
      await flushMicrotasks();
      check(pulls).deepEquals(['tailscale-ready']);
      check(drains).deepEquals(['now']);
    });
  });

  group('active conversation edge', () {
    test(
      'chat-open drain is submitted before immediate disposal can skip it',
      () {
        final container = makeContainer(autoDispose: false);
        container.read(_authProvider.notifier).set(true);
        container.read(_dbProvider.notifier).set(db);
        container.read(_clientProvider.notifier).set(client);
        container.read(syncTriggersProvider);
        pulls.clear();
        drains.clear();

        container
            .read(activeConversationProvider.notifier)
            .set(_conversation('chat-open'));
        container.dispose();

        check(drains).deepEquals(['outbox']);
      },
    );
  });

  group('lifecycle observer + periodic timer', () {
    test('resume fires a foreground pull and restarts the timer; pause '
        'cancels it; dispose removes the observer', () {
      fakeAsync((async) {
        final container = ProviderContainer(
          overrides: [
            appLifecycleProvider.overrideWithValue(lifecycle),
            isAuthenticatedProvider2.overrideWith(
              (ref) => ref.watch(_authProvider),
            ),
            isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
            appDatabaseProvider.overrideWith((ref) => ref.watch(_dbProvider)),
            syncApiClientProvider.overrideWith(
              (ref) => ref.watch(_clientProvider),
            ),
            syncEngineProvider.overrideWith(
              () => _RecordingSyncEngine(pulls, drains),
            ),
          ],
        );
        materializeReadiness(container);
        container.read(_authProvider.notifier).set(true);
        container.read(_dbProvider.notifier).set(db);
        container.read(_clientProvider.notifier).set(client);
        container.read(syncTriggersProvider);
        async.flushMicrotasks();
        pulls.clear();

        // The timer starts only after a foreground resume.
        async.elapse(kPeriodicPullInterval);
        check(countOf('periodic')).equals(0);

        // Resume: one foreground pull, timer restarted from zero.
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        async.flushMicrotasks();
        check(countOf('foreground')).equals(1);
        async.elapse(kPeriodicPullInterval);
        check(countOf('periodic')).equals(1);

        // Pause: the periodic timer must not survive backgrounding.
        binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        async.flushMicrotasks();
        async.elapse(kPeriodicPullInterval * 3);
        check(countOf('periodic')).equals(1);

        // Inactive and hidden are background-equivalent for periodic pulls.
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        async.flushMicrotasks();
        check(countOf('foreground')).equals(2);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        async.flushMicrotasks();
        async.elapse(kPeriodicPullInterval * 3);
        check(countOf('periodic')).equals(1);

        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        async.flushMicrotasks();
        check(countOf('foreground')).equals(3);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        async.flushMicrotasks();
        async.elapse(kPeriodicPullInterval * 3);
        check(countOf('periodic')).equals(1);

        // Resume restarts it.
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        async.flushMicrotasks();
        check(countOf('foreground')).equals(4);
        async.elapse(kPeriodicPullInterval);
        check(countOf('periodic')).equals(2);

        // Dispose: observer removed, timer cancelled — nothing fires again.
        container.dispose();
        async.flushMicrotasks();
        pulls.clear();
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        async.flushMicrotasks();
        async.elapse(kPeriodicPullInterval * 3);
        check(pulls).isEmpty();
      });
    });

    test('periodic tick is skipped while offline', () {
      fakeAsync((async) {
        final container = ProviderContainer(
          overrides: [
            appLifecycleProvider.overrideWithValue(lifecycle),
            isAuthenticatedProvider2.overrideWith(
              (ref) => ref.watch(_authProvider),
            ),
            isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
            appDatabaseProvider.overrideWith((ref) => ref.watch(_dbProvider)),
            syncApiClientProvider.overrideWith(
              (ref) => ref.watch(_clientProvider),
            ),
            syncEngineProvider.overrideWith(
              () => _RecordingSyncEngine(pulls, drains),
            ),
          ],
        );
        materializeReadiness(container);
        container.read(_authProvider.notifier).set(true);
        container.read(_dbProvider.notifier).set(db);
        container.read(_clientProvider.notifier).set(client);
        container.read(syncTriggersProvider);
        async.flushMicrotasks();
        container.read(_onlineProvider.notifier).set(false);
        // Riverpod delivers ref.listen edges via an event-loop task, not a
        // microtask; under fakeAsync that needs a timer flush, so elapse(zero)
        // rather than flushMicrotasks.
        async.elapse(Duration.zero);
        pulls.clear();
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        async.flushMicrotasks();
        pulls.clear();

        // Offline ticks are skipped entirely.
        async.elapse(kPeriodicPullInterval * 3);
        check(countOf('periodic')).equals(0);

        // Back online: the connectivity edge fires, and subsequent ticks run.
        container.read(_onlineProvider.notifier).set(true);
        async.elapse(Duration.zero);
        check(countOf('online')).equals(1);
        async.elapse(kPeriodicPullInterval);
        check(countOf('periodic')).equals(1);

        container.dispose();
      });
    });
  });

  group('primary sync', () {
    test('the triggers reach whichever sync owns the Chats tab', () async {
      final primaryPulls = <String>[];
      final primaryDrains = <String>[];
      final container = ProviderContainer(
        overrides: [
          appLifecycleProvider.overrideWithValue(lifecycle),
          isAuthenticatedProvider2.overrideWith(
            (ref) => ref.watch(_authProvider),
          ),
          isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
          appDatabaseProvider.overrideWith((ref) => ref.watch(_dbProvider)),
          syncApiClientProvider.overrideWith(
            (ref) => ref.watch(_clientProvider),
          ),
          syncEngineProvider.overrideWith(
            () => _RecordingSyncEngine(pulls, drains),
          ),
          primarySyncProvider.overrideWithValue(
            _RecordingPrimarySync(primaryPulls, primaryDrains),
          ),
        ],
      );
      addTearDown(container.dispose);
      materializeReadiness(container);

      container.read(syncTriggersProvider);
      container.read(_dbProvider.notifier).set(db);
      container.read(_clientProvider.notifier).set(client);
      container.read(_authProvider.notifier).set(true);
      await flushMicrotasks();
      container.read(_onlineProvider.notifier).set(false);
      await flushMicrotasks();
      container.read(_onlineProvider.notifier).set(true);
      await flushMicrotasks();

      check(primaryPulls).contains('primary:start');
      check(primaryPulls).contains('primary:online');
      check(primaryDrains).deepEquals(['primary:now']);
      // Open WebUI's engine is not the primary here, so it hears nothing.
      check(pulls).isEmpty();
      check(drains).isEmpty();
    });

    test('a LibreChat account signing in pulls through the primary sync', () async {
      final primaryPulls = <String>[];
      final engineProvider =
          NotifierProvider<_MutableValue<LibreChatSyncEngine?>,
              LibreChatSyncEngine?>(
            () => _MutableValue<LibreChatSyncEngine?>(null),
          );
      final container = ProviderContainer(
        overrides: [
          appLifecycleProvider.overrideWithValue(lifecycle),
          isAuthenticatedProvider2.overrideWith(
            (ref) => ref.watch(_authProvider),
          ),
          isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
          appDatabaseProvider.overrideWith((ref) => ref.watch(_dbProvider)),
          syncApiClientProvider.overrideWith(
            (ref) => ref.watch(_clientProvider),
          ),
          syncEngineProvider.overrideWith(
            () => _RecordingSyncEngine(pulls, drains),
          ),
          primarySyncProvider.overrideWithValue(
            _RecordingPrimarySync(primaryPulls, <String>[]),
          ),
          libreChatSyncEngineProvider.overrideWith(
            (ref) => ref.watch(engineProvider),
          ),
        ],
      );
      addTearDown(container.dispose);
      // Held as app startup holds it, so its own listeners are live.
      container.listen(syncTriggersProvider, (_, _) {});
      await flushMicrotasks();
      check(primaryPulls).isEmpty();

      const server = LibreChatServer(baseUrl: 'https://chat.example.com');
      final client = LibreChatHttpClient(
        server: server,
        adapter: FakeLibreChatServer(),
      );
      addTearDown(client.close);
      container
          .read(engineProvider.notifier)
          .set(LibreChatSyncEngine(db: db, api: LibreChatApiService(client)));
      await flushMicrotasks();
      check(primaryPulls).deepEquals(['primary:librechat-signed-in']);
    });

    test('LibreChat taking the Chats tab back pulls through it', () async {
      final primaryPulls = <String>[];
      final primaryKind =
          NotifierProvider<_MutableValue<PrimaryAccountKind>,
              PrimaryAccountKind>(
            () => _MutableValue<PrimaryAccountKind>(
              PrimaryAccountKind.libreChat,
            ),
          );
      final container = ProviderContainer(
        overrides: [
          appLifecycleProvider.overrideWithValue(lifecycle),
          isAuthenticatedProvider2.overrideWith(
            (ref) => ref.watch(_authProvider),
          ),
          isOnlineProvider.overrideWith((ref) => ref.watch(_onlineProvider)),
          appDatabaseProvider.overrideWith((ref) => ref.watch(_dbProvider)),
          syncApiClientProvider.overrideWith(
            (ref) => ref.watch(_clientProvider),
          ),
          syncEngineProvider.overrideWith(
            () => _RecordingSyncEngine(pulls, drains),
          ),
          primarySyncProvider.overrideWithValue(
            _RecordingPrimarySync(primaryPulls, <String>[]),
          ),
          primaryAccountKindProvider.overrideWith(
            (ref) => ref.watch(primaryKind),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(syncTriggersProvider, (_, _) {});
      await flushMicrotasks();

      // Open WebUI takes over, then LibreChat, signed in all along, comes
      // back: only the return pulls.
      container
          .read(primaryKind.notifier)
          .set(PrimaryAccountKind.openWebUi);
      await flushMicrotasks();
      check(primaryPulls).isEmpty();
      container
          .read(primaryKind.notifier)
          .set(PrimaryAccountKind.libreChat);
      await flushMicrotasks();
      check(primaryPulls).deepEquals(['primary:librechat-primary']);
    });

    test('is Open WebUI\'s engine by default', () {
      final container = makeContainer();
      check(
        container.read(primarySyncProvider),
      ).identicalTo(container.read(syncEngineProvider.notifier));
    });

    test('cannot sync without a client to sync through', () async {
      final container = makeContainer();
      container.read(_dbProvider.notifier).set(db);
      container.read(_authProvider.notifier).set(true);
      await flushMicrotasks();
      check(container.read(primarySyncProvider).canSync).isFalse();

      container.read(_clientProvider.notifier).set(client);
      await flushMicrotasks();
      check(container.read(primarySyncProvider).canSync).isTrue();
    });
  });
}

Conversation _conversation(String id) {
  final now = DateTime.fromMillisecondsSinceEpoch(1000);
  return Conversation(
    id: id,
    title: 'Title $id',
    createdAt: now,
    updatedAt: now,
  );
}
