import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _second = 1000000000;

/// An Open WebUI channel read on another device, and the alerts of its
/// messages.
void main() {
  late _Port port;
  late _Server server;
  late FakeAppLifecycle lifecycle;
  late ProviderContainer container;

  setUp(() {
    port = _Port();
    server = _Server();
    lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    container = ProviderContainer(
      overrides: [
        deliveredNotificationsPortProvider.overrideWithValue(port),
        appLifecycleProvider.overrideWithValue(lifecycle),
        settledActiveAccountIdProvider.overrideWith(_Account.new),
        apiServiceProvider.overrideWithValue(server),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        isAuthenticatedProvider2.overrideWith((ref) => ref.watch(_signedIn)),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> start() async {
    container.listen(channelMessagesReadElsewhereProvider, (_, _) {});
    await pumpEventQueue();
  }

  Future<void> comeBack() async {
    lifecycle
      ..emit(AppLifecyclePhase.paused)
      ..emit(AppLifecyclePhase.resumed);
    await pumpEventQueue();
  }

  test('a channel read elsewhere loses the messages it had by then, and keeps '
      'what may be newer', () async {
    server.readAt.addAll({
      'c1': 200 * _second + 900000000,
      'never-read': null,
      'c9': 200 * _second,
    });
    port
      ..shown.addAll({
        for (final id in ['before', 'same-second', 'after', 'thread-reply'])
          id: 'owui:acct-a|channel:c1',
        'never-read': 'owui:acct-a|channel:never-read',
        // The person has left it: it can't be read.
        'left': 'owui:acct-a|channel:left',
        'chat': 'owui:acct-a|chat:c1',
        'other-account': 'owui:acct-b|channel:c1',
        'other-channel': 'owui:acct-a|channel:c9',
      })
      ..builtAt.addAll({
        for (final id in port.shown.keys)
          if (id != 'thread-reply') id: 100,
        'same-second': 200,
        'after': 300,
      });
    await start();
    check(port.shown.keys).unorderedEquals([
      'same-second',
      'after',
      'thread-reply',
      'never-read',
      'left',
      'chat',
      'other-account',
    ]);
    check(server.asked).unorderedEquals(['c1', 'never-read', 'left', 'c9']);
  });

  test('a channel is asked for on a sign-in and on a return to the app, and '
      'only while a message of it is shown', () async {
    container.read(_signedIn.notifier).set(false);
    server.readAt['c1'] = 200 * _second;
    port
      ..shown.addAll({
        'message': 'owui:acct-a|channel:c1',
        'thread-reply': 'owui:acct-a|channel:c2',
      })
      ..builtAt['message'] = 100;
    await start();
    check(server.asked).isEmpty();

    container.read(_signedIn.notifier).set(true);
    await pumpEventQueue();
    check(server.asked).deepEquals(['c1']);
    check(port.shown.keys).deepEquals(['thread-reply']);

    await comeBack();
    check(server.asked).deepEquals(['c1']);
    port
      ..shown['message'] = 'owui:acct-a|channel:c1'
      ..builtAt['message'] = 150;
    await comeBack();
    check(port.shown.keys).deepEquals(['thread-reply']);
  });

  test('a return to the app takes the place of a look not over yet', () async {
    port
      ..shown['message'] = 'owui:acct-a|channel:c1'
      ..builtAt['message'] = 100
      ..held = Completer<void>();
    await start();
    await comeBack();
    port.held!.complete();
    await pumpEventQueue();
    check(server.asked).deepEquals(['c1']);
  });

  test('nothing is asked for while the app is hidden', () async {
    port
      ..shown['message'] = 'owui:acct-a|channel:c1'
      ..builtAt['message'] = 100;
    lifecycle.emit(AppLifecyclePhase.hidden);
    await start();
    check(server.asked).isEmpty();
    await comeBack();
    check(server.asked).deepEquals(['c1']);
  });

  test('no channel is asked for with the service of the account being '
      'switched to', () async {
    server.serverConfig = server.serverConfig.copyWith(id: 'acct-b');
    port
      ..shown['message'] = 'owui:acct-a|channel:c1'
      ..builtAt['message'] = 100;
    await start();
    check(server.asked).isEmpty();
  });

  for (final (what, change) in <(String, void Function())>[
    (
      'another account is in use',
      () {
        (container.read(settledActiveAccountIdProvider.notifier) as _Account)
            .settle('acct-b');
      },
    ),
    (
      'its account signed in anew',
      () {
        container.invalidate(openWebUiAuthSessionEpochProvider);
      },
    ),
  ]) {
    test('nothing goes when $what by the answer', () async {
      server
        ..readAt['c1'] = 200 * _second
        ..answer = Completer<void>();
      port
        ..shown['message'] = 'owui:acct-a|channel:c1'
        ..builtAt['message'] = 100;
      await start();
      change();
      // Only the first request is answered.
      server
        ..readAt['c1'] = null
        ..answer!.complete();
      await pumpEventQueue();
      check(port.shown).isNotEmpty();
    });
  }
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

final class _Server implements ApiService {
  /// When each channel was last read, in nanoseconds; one not here is refused.
  final readAt = <String, int?>{};
  final asked = <String>[];
  Completer<void>? answer;

  @override
  ServerConfig serverConfig = const ServerConfig(
    id: 'acct-a',
    name: 'Home server',
    url: 'https://home.example.test',
  );

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    Object? authSnapshot,
  }) async {
    asked.add(channelId);
    if (!readAt.containsKey(channelId)) throw StateError('403');
    final channel = {'id': channelId, 'last_read_at': readAt[channelId]};
    await answer?.future;
    return channel;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';

  void settle(String id) => state = id;
}

final _signedIn = NotifierProvider<_SignedIn, bool>(_SignedIn.new);

final class _SignedIn extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool signedIn) => state = signedIn;
}
