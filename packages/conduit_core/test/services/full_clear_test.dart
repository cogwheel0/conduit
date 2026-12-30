import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:fake_async/fake_async.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/sign_out_device.dart' show FakeWebView;
import '../support/two_kinds_device.dart';

final class _Secrets extends InMemorySecureKeyValueStore {
  bool fails = false;

  @override
  Future<void> deleteAll() async {
    if (fails) throw StateError('not deleted');
    await super.deleteAll();
  }
}

/// A full sign-out's clear of the device, and what comes right before it.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test(
    'what frames the clear runs with it alone, and is told how it went',
    () async {
      final directory = Directory.systemTemp.createTempSync('full-clear');
      addTearDown(() => directory.deleteSync(recursive: true));
      Hive.init(directory.path);
      addTearDown(Hive.close);
      final workers = WorkerManager(maxConcurrentTasks: 1);
      addTearDown(workers.dispose);
      final secrets = _Secrets();
      Future<Box<dynamic>> box(String name) => Hive.openBox<dynamic>(name);
      final storage = OptimizedStorageService(
        secureStorage: secrets,
        boxes: HiveBoxes(
          preferences: await box(HiveBoxNames.preferences),
          caches: await box(HiveBoxNames.caches),
          attachmentQueue: await box(HiveBoxNames.attachmentQueue),
          metadata: await box(HiveBoxNames.metadata),
        ),
        workerManager: workers,
      );
      final ran = <String>[];
      Future<bool> clear({required bool may}) => storage.clearAllIf(
        canClear: () => may,
        preserveServerDetails: false,
        onClear: () async => ran.add('begun'),
        onCleared: ({required whole}) async => ran.add('whole: $whole'),
      );
      check(await clear(may: false)).isFalse();
      check(ran).isEmpty();
      secrets.fails = true;
      await check(clear(may: true)).throws<StateError>();
      secrets.fails = false;
      check(await clear(may: true)).isTrue();
      check(ran).deepEquals(['begun', 'whole: false', 'begun', 'whole: true']);
    },
  );

  test('no database of an account that is gone is opened again', () async {
    final device = await TwoKindsDevice.open();
    addTearDown(device.close);
    // The browser's data outlasts the databases.
    final webView = FakeWebView()..holdPurges = Completer<void>();
    final wiped = Completer<void>();
    final process = await device.start(
      save: ['owui', 'work'],
      overrides: [
        cookieJarProvider.overrideWithValue(webView),
        openWebUiDatabaseSweepProvider.overrideWith((ref) {
          final manager = ref.watch(databaseManagerProvider);
          return () => manager.finishPendingWipe().then(wiped.complete);
        }),
      ],
    );
    await process.opened();
    final app = process.container;
    // As the chat list does, and whatever else shows the account's data.
    var opened = 0;
    app.listen(appDatabaseProvider, (_, database) {
      if (database == null) return;
      opened++;
      database.customSelect('SELECT 1').get().ignore();
    }, fireImmediately: true);
    check(opened).equals(1);
    final databases = app.read(databaseManagerProvider);
    final signingOut = app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: false);
    await webView.purgeAsked.future;
    await wiped.future;
    await pumpEventQueue();
    webView.holdPurges!.complete();
    await signingOut;
    await pumpEventQueue();
    check(opened).equals(1);
    check(await databases.serverDatabaseFileNames()).isEmpty();
  });

  for (final (once, cleared, signsIn) in [
    ('it began, and somebody signed in', false, true),
    ('it cleared the device, and somebody signed in', true, true),
    ('it cleared the device', true, false),
  ]) {
    test('another sign-out of everything runs after the first, asked for once '
        '$once', () async {
      final device = await TwoKindsDevice.open();
      addTearDown(device.close);
      final webView = FakeWebView()..holdPurges = Completer<void>();
      final wiped = Completer<void>();
      final process = await device.start(
        save: ['owui'],
        overrides: [
          cookieJarProvider.overrideWithValue(webView),
          openWebUiDatabaseSweepProvider.overrideWith((ref) {
            final manager = ref.watch(databaseManagerProvider);
            return () async {
              await manager.finishPendingWipe();
              if (!wiped.isCompleted) wiped.complete();
            };
          }),
        ],
      );
      await process.opened();
      final app = process.container;
      final auth = app.read(authStateManagerProvider.notifier);
      Future<SignOutRequestResult> signOut() =>
          app.read(signOutCoordinatorProvider).signOut(keepServerDetails: true);
      final first = signOut();
      check(signOut()).identicalTo(first);
      await (cleared ? wiped : webView.purgeAsked).future;
      if (signsIn) check(await auth.login('ada@example.com', 'pw')).isTrue();

      final second = signOut();
      webView.holdPurges!.complete();

      check(await second).equals(SignOutRequestResult.completed);
      check(webView.marksForAll).equals(2);
      check(app.read(authStateManagerProvider).value?.isAuthenticated)
          .equals(false);
      check(await process.storage.getAuthToken()).isNull();
    });
  }

  test(
    "Hermes's answers stop at once, and their server is waited for only so "
    'long',
    () => fakeAsync((time) {
      final container = ProviderContainer(
        overrides: [secureStorageProvider.overrideWithValue(_Secrets())],
      );
      final config = container.read(hermesConfigProvider.notifier);
      time.elapse(const Duration(seconds: 1));
      final answer = CancelToken();
      container
          .read(hermesRunRegistryProvider)
          .register(
            legacyHermesRunKey('answer'),
            runId: 'run',
            cancelToken: answer,
            subscription: StreamController<void>().stream.listen((_) {}),
            stopRemote: (_) => Completer<void>().future,
          );
      var blocked = false;
      config.blockMutationsForAppDataClear().then((_) => blocked = true);
      time.elapse(const Duration(seconds: 1));
      check(answer.isCancelled).isTrue();
      check(blocked).isFalse();
      time.elapse(const Duration(seconds: 5));
      check(blocked).isTrue();
      container.dispose();
      time.elapse(const Duration(seconds: 1));
    }),
  );
}
