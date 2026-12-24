import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A Hermes session read on another device, and the alerts of its replies.
void main() {
  late _Port port;
  late _Gateway gateway;
  late FakeAppLifecycle lifecycle;
  late _Config config;
  late ProviderContainer container;

  setUp(() {
    config = _Config();
    port = _Port();
    gateway = _Gateway();
    lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    container = ProviderContainer(
      overrides: [
        deliveredNotificationsPortProvider.overrideWithValue(port),
        appLifecycleProvider.overrideWithValue(lifecycle),
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_service)),
        _service.overrideWith(() => _Service(gateway)),
        hermesConfigProvider.overrideWith(() => config),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> start() async {
    container.listen(hermesRepliesReadElsewhereProvider, (_, _) {});
    await pumpEventQueue();
  }

  Future<void> comeBack() async {
    lifecycle
      ..emit(AppLifecyclePhase.paused)
      ..emit(AppLifecyclePhase.resumed);
    await pumpEventQueue();
  }

  test('a session read elsewhere loses the replies it had by then, and keeps '
      'what may be newer', () async {
    gateway.sessions = [
      {'id': 's1', 'last_read_at': 200.9},
      {'id': 'marked-unread', 'last_read_at': 0.0},
      {'id': 'untracked', 'last_read_at': null},
      {'id': 'older-gateway'},
    ];
    port
      ..shown.addAll({
        for (final id in ['before', 'same-second', 'after', 'waiting'])
          id: 'hermes:home|hermes:s1',
        for (final id in ['marked-unread', 'untracked', 'older-gateway'])
          id: 'hermes:home|hermes:$id',
        'not-listed': 'hermes:home|hermes:s9',
        'other-connection': 'hermes:work|hermes:s1',
      })
      ..builtAt.addAll({
        for (final id in port.shown.keys)
          if (id != 'waiting') id: 100,
        'same-second': 200,
        'after': 300,
      });
    await start();
    check(port.shown.keys).unorderedEquals([
      'same-second',
      'after',
      'waiting',
      'marked-unread',
      'untracked',
      'older-gateway',
      'not-listed',
      'other-connection',
    ]);
  });

  test('the sessions are asked for on a return to the app, and only while a '
      'reply of this connection is shown', () async {
    port
      ..shown.addAll({
        'chat': 'owui:acct-a|chat:c1',
        'waiting': 'hermes:home|hermes:s1',
      })
      ..builtAt['chat'] = 100;
    await start();
    await comeBack();
    check(gateway.asked).equals(0);

    port
      ..shown['reply'] = 'hermes:home|hermes:s1'
      ..builtAt['reply'] = 100;
    gateway.sessions = [
      {'id': 's1', 'last_read_at': 200.0},
    ];
    await comeBack();
    check(gateway.asked).equals(1);
    check(port.shown.keys).unorderedEquals(['chat', 'waiting']);
  });

  for (final (what, change) in <(String, FutureOr<void> Function())>[
    (
      'another connection is in use',
      () {
        container.read(_service.notifier).use(_Gateway(connectionId: 'work'));
      },
    ),
    ('the request fails', () => gateway.failure = TimeoutException('list')),
    (
      'a switch to another connection is under way',
      () {
        config.changing = true;
      },
    ),
    (
      'a later look found it marked unread',
      () async {
        final first = gateway.answer;
        gateway
          ..sessions = [
            {'id': 's1', 'last_read_at': 0.0},
          ]
          ..answer = null;
        await comeBack();
        gateway.answer = first;
      },
    ),
    (
      'the session was marked unread here',
      () => container
          .read(hermesSessionsProvider.notifier)
          .setUnread(_session, true),
    ),
  ]) {
    test('nothing goes when $what by the answer', () async {
      port
        ..shown['reply'] = 'hermes:home|hermes:s1'
        ..builtAt['reply'] = 100;
      gateway
        ..sessions = [
          {'id': 's1', 'last_read_at': 200.0},
        ]
        ..answer = Completer<void>();
      await start();
      await change();
      gateway.answer!.complete();
      await pumpEventQueue();
      check(port.shown).isNotEmpty();
    });
  }

  test(
    'nothing goes by an answer from while the session is being marked unread '
    'here',
    () async {
      await start();
      port
        ..shown['reply'] = 'hermes:home|hermes:s1'
        ..builtAt['reply'] = 100;
      gateway
        ..sessions = [
          {'id': 's1', 'last_read_at': 200.0},
        ]
        ..saved = Completer<void>();
      final marked = container
          .read(hermesSessionsProvider.notifier)
          .setUnread(_session, true);
      final asked = gateway.asked;
      await comeBack();
      check(gateway.asked).isGreaterThan(asked);
      check(port.shown).isNotEmpty();
      gateway.saved!.complete();
      await marked;
    },
  );

  test('marking a session unread keeps the alerts of no other one', () async {
    port
      ..shown.addAll({
        'marked': 'hermes:home|hermes:s1',
        'read': 'hermes:home|hermes:s2',
      })
      ..builtAt.addAll({'marked': 100, 'read': 100});
    gateway
      ..sessions = [
        {'id': 's1', 'last_read_at': 200.0},
        {'id': 's2', 'last_read_at': 200.0},
      ]
      ..answer = Completer<void>();
    await start();
    await container
        .read(hermesSessionsProvider.notifier)
        .setUnread(_session, true);
    gateway.answer!.complete();
    await pumpEventQueue();
    check(port.shown.keys).unorderedEquals(['marked']);
    // The next answer was asked for since, and counts for that one again.
    await comeBack();
    check(port.shown).isEmpty();
  });

  test('a session marked unread on the connection left behind keeps no alert '
      'of the one in use', () async {
    await start();
    gateway.saved = Completer<void>();
    final marked = container
        .read(hermesSessionsProvider.notifier)
        .setUnread(_session, true);
    port
      ..shown['reply'] = 'hermes:work|hermes:s1'
      ..builtAt['reply'] = 100;
    final next = _Gateway(connectionId: 'work')
      ..sessions = [
        {'id': 's1', 'last_read_at': 200.0},
      ]
      ..answer = Completer<void>();
    container.read(_service.notifier).use(next);
    await pumpEventQueue();
    gateway.saved!.complete();
    await marked;
    next.answer!.complete();
    await pumpEventQueue();
    check(port.shown).isEmpty();
  });

  test('scheduled runs push no chat out of the sessions asked for', () async {
    port
      ..shown['reply'] = 'hermes:home|hermes:s1'
      ..builtAt['reply'] = 100;
    gateway.sessions = [
      for (var run = 0; run < 100; run++)
        {'id': 'run-$run', 'source': 'cron', 'last_read_at': null},
      {'id': 's1', 'source': 'cli', 'last_read_at': 200.0},
    ];
    await start();
    check(port.shown).isEmpty();
  });

  test('the alert of a scheduled run stays, also when an older Hermes lists '
      'the run all the same', () async {
    port
      ..shown['run'] = 'hermes:home|hermes:run'
      ..builtAt['run'] = 100;
    gateway
      ..listsScheduledRuns = true
      ..sessions = [
        {'id': 'run', 'source': 'cron', 'last_read_at': 200.0},
      ];
    await start();
    check(gateway.asked).equals(1);
    check(port.shown).isNotEmpty();
  });

  test(
    'a connection left while its alerts are looked at is not asked',
    () async {
      port
        ..shown['reply'] = 'hermes:home|hermes:s1'
        ..builtAt['reply'] = 100
        ..held = Completer<void>();
      await start();
      container.read(_service.notifier).use(_Gateway(connectionId: 'work'));
      port.held!.complete();
      await pumpEventQueue();
      check(gateway.asked).equals(0);
    },
  );

  test('nothing is asked for while the app is hidden', () async {
    port
      ..shown['reply'] = 'hermes:home|hermes:s1'
      ..builtAt['reply'] = 100;
    lifecycle.emit(AppLifecyclePhase.hidden);
    await start();
    check(gateway.asked).equals(0);
    await comeBack();
    check(gateway.asked).equals(1);
  });

  test('the API server, which says no read time, is not asked', () async {
    port
      ..shown['reply'] = 'hermes:home|hermes:s1'
      ..builtAt['reply'] = 100;
    gateway.mode = HermesBackendMode.responsesApi;
    await start();
    check(gateway.asked).equals(0);
  });
}

const _session = HermesSessionSummary(id: 's1', title: 'Kiln', unread: false);

class _Config extends HermesConfigController {
  /// Whether a switch to another connection is under way.
  bool changing = false;

  @override
  HermesConfig build() => const HermesConfig(connectionId: 'home');

  @override
  int? captureSessionActionAdmission() => changing ? null : 0;

  @override
  bool sessionActionAdmissionIsCurrent(int admission) => !changing;
}

final class _Port extends NoDeliveredNotifications {
  final shown = <String, String>{};
  final builtAt = <String, int>{};

  /// What the list of those shown waits for.
  Completer<void>? held;

  @override
  Future<List<DeliveredNotification>> delivered() async {
    await held?.future;
    return [
      for (final MapEntry(key: id, value: thread) in shown.entries)
        (id: id, thread: thread),
    ];
  }

  @override
  Future<Map<String, int>> replyTimes() async => {...builtAt};

  @override
  Future<void> cancel(List<String> ids) async =>
      shown.removeWhere((id, _) => ids.contains(id));
}

final class _Gateway implements HermesBackendService {
  _Gateway({this.connectionId = 'home'});

  final String connectionId;
  HermesBackendMode mode = HermesBackendMode.desktopGateway;
  List<Map<String, dynamic>> sessions = [];
  int asked = 0;
  Object? failure;
  Completer<void>? answer;

  /// An older gateway, which does not leave scheduled runs out.
  bool listsScheduledRuns = false;

  /// What marking a session waits for.
  Completer<void>? saved;

  @override
  HermesConfig get config =>
      HermesConfig(connectionId: connectionId, mode: mode);

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async {
    asked += 1;
    // The newest page, as Hermes answers.
    final listed = [
      for (final session in sessions)
        if (listsScheduledRuns ||
            !excludeScheduledRuns ||
            session['source'] != 'cron')
          session,
    ].take(100).toList();
    await answer?.future;
    if (failure case final failure?) throw failure;
    return listed;
  }

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async => saved?.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final _service = NotifierProvider<_Service, HermesBackendService?>(
  () => _Service(null),
);

final class _Service extends Notifier<HermesBackendService?> {
  _Service(this.initial);

  final HermesBackendService? initial;

  @override
  HermesBackendService? build() => initial;

  void use(HermesBackendService service) => state = service;
}
