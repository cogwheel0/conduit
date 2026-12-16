@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/hermes_rooms_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/window_client.dart';

/// Hermes read state against a fake of its API server, which keeps it as
/// the real one does (`last_read_at` per session, `unread` on each row).
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;
  late HermesService hermes;
  final delivered = _Delivered();
  ServerConfig? server;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-read-state-test');
    runtime = await startTestCore(
      temporary,
      overrides: [
        deliveredNotificationsPortProvider.overrideWithValue(delivered),
        activeServerProvider.overrideWith((ref) async => server),
      ],
    );
    hermesServer = await FakeHermesServer.start();
  });

  setUp(() {
    delivered
      ..shown.clear()
      ..onRemoved = null;
    hermesServer
      ..sessions.clear()
      ..onSessionList = null;
  });

  tearDownAll(() async {
    await hermesServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Future<void> connect() async {
    hermes = HermesService(runtime.container, events: EventBus());
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
  }

  test('Mark All as Read on the API server marks its unread sessions read; '
      'one it refuses keeps its dot', () async {
    await connect();
    String unread(String title, {bool refused = false}) {
      final id = hermesServer.seedForeign(title: title, source: 'api_server');
      hermesServer.sessions[id]!
        ..['last_active'] = 2.0
        ..['last_read_at'] = 1.0;
      if (refused) hermesServer.sessions[id]!['refuse_changes'] = true;
      return id;
    }

    final ferry = unread('Ferry times');
    final kite = unread('Kite repairs', refused: true);
    bool? dot(HermesSessions listed, String id) =>
        listed.sessions.firstWhere((s) => s.id == id).unread;
    var listed = await hermes.sessions();
    check([dot(listed, ferry), dot(listed, kite)]).deepEquals([true, true]);

    final marked = await hermes.markAllRead();
    check(marked.notMarked).equals(1);
    check([dot(marked.sessions, ferry), dot(marked.sessions, kite)])
        .deepEquals([false, true]);
    listed = await hermes.sessions();
    check([dot(listed, ferry), dot(listed, kite)]).deepEquals([false, true]);
  });

  test('Mark All as Read leaves the notification of a reply that arrived '
      'while it went through the sessions', () async {
    await connect();
    final threads = <String>[];
    for (final title in ['Tide tables', 'Seed swap']) {
      final id = hermesServer.seedForeign(title: title, source: 'api_server');
      hermesServer.sessions[id]!
        ..['last_active'] = 2.0
        ..['last_read_at'] = 1.0;
      final connection = runtime.container.read(
        hermesActiveConnectionIdProvider,
      );
      threads.add('hermes:$connection|hermes:$id');
      delivered.shown['seen $title'] = threads.last;
    }
    // Both sessions get a reply as the first of them is cleared.
    delivered.onRemoved = () {
      delivered.onRemoved = null;
      for (final thread in threads) {
        delivered.shown['late $thread'] = thread;
      }
    };

    await hermes.markAllRead();
    await pumpEventQueue();
    check(delivered.shown.keys)
        .unorderedEquals([for (final thread in threads) 'late $thread']);
  });

  test('Mark All as Read leaves the notification of a reply that arrived '
      'while the rooms were marked', () async {
    await connect();
    final id = hermesServer.seedForeign(title: 'Kiln log', source: 'api_server');
    hermesServer.sessions[id]!
      ..['last_active'] = 2.0
      ..['last_read_at'] = 1.0;
    final connection = runtime.container.read(hermesActiveConnectionIdProvider);
    final thread = 'hermes:$connection|hermes:$id';
    delivered.shown['seen'] = thread;
    final events = EventBus();
    final rooms = HermesRoomsService(
      runtime.container,
      events,
      connection: hermes.connection,
    );
    addTearDown(rooms.dispose);
    final marking = Completer<void>();
    final marked = Completer<void>();
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore(),
      writeInterceptor: (_, key, _) async {
        if (key == 'desktop_hermes_room_seen_v1' && !marking.isCompleted) {
          marking.complete();
          await marked.future;
        }
        return null;
      },
    );
    addTearDown(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    final client = await windowClientOver(
      events,
      () => CoreServices(hermes: hermes, hermesRooms: rooms),
    );

    final all = client.sendRequest(ConduitMethods.hermesMarkAllRead);
    await marking.future;
    delivered.shown['late'] = thread;
    // Another account's server, over the same connection: the rooms are
    // marked, so the sessions are too.
    addTearDown(() {
      server = null;
      runtime.container.invalidate(activeServerProvider);
    });
    server = const ServerConfig(
      id: 'other',
      name: 'Other',
      url: 'https://other.example',
    );
    runtime.container.invalidate(activeServerProvider);
    await runtime.container.read(activeServerProvider.future);
    await pumpEventQueue();
    marked.complete();
    await all;
    await pumpEventQueue();
    check(delivered.shown.keys).deepEquals(['late']);
    check(hermesServer.sessions[id]!['last_read_at']).not((it) => it.equals(1.0));
  });

  test('Mark as Read leaves the notification of a reply that arrived while '
      'the session was looked up', () async {
    await connect();
    final id = hermesServer.seedForeign(title: 'Moth trap', source: 'api_server');
    hermesServer.sessions[id]!
      ..['last_active'] = 2.0
      ..['last_read_at'] = 1.0;
    final connection = runtime.container.read(hermesActiveConnectionIdProvider);
    final thread = 'hermes:$connection|hermes:$id';
    delivered.shown['seen'] = thread;
    hermesServer.onSessionList = () => delivered.shown['late'] = thread;
    final client = await windowClientOver(
      EventBus(),
      () => CoreServices(hermes: hermes),
    );

    await client.sendRequest(
      ConduitMethods.hermesSessionsUpdate,
      HermesSessionUpdate(id: id, unread: false).toJson(),
    );
    await pumpEventQueue();
    check(delivered.shown.keys).deepEquals(['late']);
  });

  test(
    'a session another app started can be marked unread, then read',
    () async {
      await connect();
      final id = hermesServer.seedForeign(title: 'Tide tables');
      bool? dot(HermesSessions listed) =>
          listed.sessions.firstWhere((s) => s.id == id).unread;

      var changed = await hermes.update(
        HermesSessionUpdate(id: id, unread: true),
      );
      check(dot(changed)).equals(true);
      check(dot(await hermes.sessions())).equals(true);

      changed = await hermes.update(HermesSessionUpdate(id: id, unread: false));
      check(dot(changed)).equals(false);
      check(dot(await hermes.sessions())).equals(false);
    },
  );
}

final class _Delivered extends NoDeliveredNotifications {
  /// What the system shows: each notification's thread, by its id.
  final shown = <String, String>{};

  /// Called once something was removed.
  void Function()? onRemoved;

  void _remove(bool Function(String id, String thread) gone) {
    final before = shown.length;
    shown.removeWhere(gone);
    if (shown.length < before) onRemoved?.call();
  }

  @override
  Future<void> cancelThreads(List<String> threads) async =>
      _remove((_, thread) => threads.contains(thread));

  @override
  Future<List<({String id, String thread})>> delivered() async => [
    for (final MapEntry(key: id, value: thread) in shown.entries)
      (id: id, thread: thread),
  ];

  @override
  Future<void> cancel(List<String> ids) async =>
      _remove((id, _) => ids.contains(id));
}
