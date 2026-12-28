import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:fake_async/fake_async.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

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

  test('what frames the clear runs with it alone, and is told how it went',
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
  });

  test("Hermes's answers stop at once, and their server is waited for only so "
      'long', () => fakeAsync((time) {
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
  }));
}
