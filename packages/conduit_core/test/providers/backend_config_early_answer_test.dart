import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

/// Answers each read of the settings when its test does.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  final List<Completer<BackendConfig?>> reads = [];

  @override
  Future<BackendConfig?> getBackendConfig({
    ApiAuthSnapshot? authSnapshot,
    bool withAudio = true,
  }) {
    reads.add(Completer());
    return reads.last.future;
  }
}

/// Finds nothing kept, as before the account is known.
final class _Storage implements OptimizedStorageService {
  /// The versions of the settings saved.
  final List<String?> saved = [];

  /// While set, what is kept is found once it completes.
  Completer<void>? holdKept;

  @override
  Future<BackendConfig?> getLocalBackendConfig() async {
    await holdKept?.future;
    return null;
  }

  @override
  Future<void> saveLocalBackendConfig(BackendConfig? config) async =>
      saved.add(config?.version);

  @override
  Future<void> saveLocalTransportOptions(
    SocketTransportAvailability? options,
  ) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// The settings of a start, answered before the account is known. Until then
/// nothing can be kept of them, and they are built again when it is.
void main() {
  late _Api api;
  late _Storage storage;
  late ProviderContainer container;
  late Completer<ServerConfig?> server;

  Future<void> settle() async {
    for (var turn = 0; turn < 30; turn++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  String? shown() => container.read(backendConfigProvider).value?.version;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    await PreferencesStore.put(PreferenceKeys.activeServerId, _server.id);
    api = _Api();
    storage = _Storage();
    server = Completer();
    container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        activeServerProvider.overrideWith((ref) => server.future),
        apiServiceProvider.overrideWithValue(api),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
      ],
    );
    addTearDown(PreferencesStore.debugReset);
    addTearDown(container.dispose);
    container.listen(backendConfigProvider, (_, _) {});
  });

  Future<void> firstAnswered() async {
    server.complete(_server);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_server.id);
    await settle();
    api.reads.single.complete(const BackendConfig(version: 'first'));
    await settle();
    check(shown()).equals('first');
  }

  for (final (how, end) in <(String, void Function(Completer<BackendConfig?>))>[
    ('fails', (read) => read.completeError(StateError('no answer'))),
    ('says nothing', (read) => read.complete(null)),
  ]) {
    test('a newer read under way as the account becomes known, which $how, '
        'leaves the answer shown, saved for that account', () async {
      await firstAnswered();
      final asked = container.read(backendConfigProvider.notifier).refresh();
      await settle();
      check(api.reads.length).equals(2);

      container.read(openWebUiDatabaseAccessProvider.notifier).open();
      await settle();
      end(api.reads.last);
      await asked;
      await settle();

      check(shown()).equals('first');
      check(storage.saved).deepEquals(['first', 'first']);
    });
  }

  test('an answer that is the same is told to nobody', () async {
    await firstAnswered();
    var told = 0;
    container.listen(backendConfigProvider, (_, _) => told++);
    for (final version in ['first', 'second']) {
      final asked = container.read(backendConfigProvider.notifier).refresh();
      await settle();
      api.reads.last.complete(BackendConfig(version: version));
      await asked;
      await settle();
      check(shown()).equals(version);
      check(told).equals(version == 'first' ? 0 : 1);
    }
  });

  test('closed while it is built again, it raises nothing', () async {
    final escaped = <Object>[];
    await runZonedGuarded(() async {
      await firstAnswered();
      storage.holdKept = Completer();
      container.read(openWebUiDatabaseAccessProvider.notifier).open();
      final built = container.read(backendConfigProvider.future);
      unawaited(built.then((_) {}, onError: escaped.add));
      await settle();
      container.dispose();
      storage.holdKept!.complete();
      await settle();
    }, (error, _) => escaped.add(error));
    check(escaped).isEmpty();
  });

  test('a newer read under way as the account becomes known is the one '
      'shown and saved in the end', () async {
    await firstAnswered();
    final asked = container.read(backendConfigProvider.notifier).refresh();
    await settle();
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    await settle();
    api.reads.last.complete(const BackendConfig(version: 'second'));
    await asked;
    await settle();

    check(shown()).equals('second');
    check(storage.saved.last).equals('second');
  });

  test('a read asked for by somebody, as the account becomes known under it, '
      'is shown once it is told to be done', () async {
    await firstAnswered();
    final asked = container.read(backendConfigProvider.notifier).refresh();
    await settle();
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    api.reads.last.complete(const BackendConfig(version: 'second'));
    await asked;

    final answer = await container.read(backendConfigProvider.future);
    check(answer?.version).equals('second');
    await settle();
    check(shown()).equals('second');
    check(storage.saved.last).equals('second');
  });

  test('a read asked for by one session is not shown to another, begun as the '
      'account becomes known', () async {
    await firstAnswered();
    final asked = container.read(backendConfigProvider.notifier).refresh();
    await settle();
    container
        .read(apiAuthTokenMirrorProvider.notifier)
        .set('token', account: 'account');
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    api.reads[1].complete(const BackendConfig(version: 'second'));
    await asked;
    await settle();

    check(shown()).not((it) => it.equals('second'));
    check(storage.saved).not((it) => it.contains('second'));
  });

  test('an answer as to nobody, come while a reader waits for the server in '
      'use, is not the one it wanted', () async {
    final settings = container.read(backendConfigProvider.notifier);
    await settle();
    var told = false;
    final wanted = settings
        .refresh(firstWillDo: true)
        .whenComplete(() => told = true);
    await settings.cacheForServer(
      const BackendConfig(version: '0.14.2'),
      _server.id,
    );
    await settle();
    check(shown()).equals('0.14.2');
    check(api.reads).isEmpty();

    server.complete(_server);
    await settle();
    check(api.reads).isNotEmpty();
    check(told).isFalse();
    for (final read in api.reads) {
      read.complete(
        const BackendConfig(version: '0.14.3', enableCalendar: true),
      );
    }
    await wanted;
    await settle();
    check(shown()).equals('0.14.3');
  });

  for (final (signedIn, what) in [
    (true, 'leaves the place to the answer the session waits for'),
    (false, 'is shown while nobody is signed in'),
  ]) {
    test('a check from before the sign-in, kept once what is saved was read, '
        '$what', () async {
      storage.holdKept = Completer();
      server.complete(_server);
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set(_server.id);
      final settings = container.read(backendConfigProvider.notifier);
      final kept = settings.cacheBeforeSignIn(
        const BackendConfig(version: 'checked'),
        _server.id,
      );
      await settle();
      Future<void>? asked;
      if (signedIn) {
        container
            .read(apiAuthTokenMirrorProvider.notifier)
            .set('token', account: 'account');
        asked = settings.refresh(firstWillDo: true);
        await settle();
        check(api.reads).isNotEmpty();
      }
      storage.holdKept!.complete();
      await kept;
      await settle();
      check(shown()).equals(signedIn ? null : 'checked');
      if (!signedIn) return;

      for (final read in api.reads) {
        read.complete(const BackendConfig(version: 'session'));
      }
      await asked;
      await settle();
      check(shown()).equals('session');
      check(storage.saved.toSet()).deepEquals({'session'});
    });
  }
}
