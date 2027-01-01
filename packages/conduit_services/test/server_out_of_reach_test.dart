@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

const _users = {
  'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
};

/// What `servers.status` and `servers.changed` say of a server the core's own
/// checks found out of reach, against a fake Open WebUI.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late AccountsService accounts;
  late ServersService servers;
  late List<String> heard;

  Future<String> signIn(FakeOwuiAuthServer to, String name) async {
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: name, url: to.url),
        force: true,
      ),
    );
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    return added.accounts.activeAccountId!;
  }

  Future<ServerReachability> status() async =>
      (await servers.status()).reachability;

  /// The core's three looks at a server that is gone, without the waits
  /// between them.
  Future<void> coreLooks() async {
    for (var look = 0; look < 3; look++) {
      await runtime.container.read(connectivityServiceProvider).checkNow();
    }
    await pumpEventQueue();
  }

  /// Completes with the next `servers.changed`.
  Future<void> told() {
    final done = Completer<void>();
    late final void Function() untap;
    untap = events.tap((event, _, _) {
      if (event != ConduitEvents.serversChanged || done.isCompleted) return;
      done.complete();
      scheduleMicrotask(untap);
    });
    return done.future;
  }

  setUp(() async {
    ConnectivityService.debugResetTrafficSignals();
    final temporary = Directory.systemTemp.createTempSync('out-of-reach');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(users: _users);
    addTearDown(owui.close);
    events = EventBus();
    accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    servers = ServersService(runtime.container, events: events);
    addTearDown(servers.dispose);
    // A sign-in has the chats pulled a moment later: begun before the server goes,
    // that would ask it, or have its answer, in the middle of a test.
    final pulls = Completer<void>();
    owui.onRequest = (request) {
      if (request == 'GET /api/v1/chats/' && !pulls.isCompleted) {
        pulls.complete();
      }
    };
    await signIn(owui, 'Lab');
    await pulls.future;
    owui.onRequest = null;
    await runtime.container
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'test');
    check(await status()).equals(ServerReachability.reachable);
    heard = [];
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.serversChanged) heard.add(event);
      }),
    );
  });

  test('a window is told as the core finds the server gone, and as anything '
      'it answers brings it back', () async {
    owui.chats.stopServer();
    await runtime.container.read(connectivityServiceProvider).checkNow();
    await pumpEventQueue();
    check(because: 'one failed look', heard).isEmpty();
    await coreLooks();
    check(heard).length.equals(1);
    check(await status()).equals(ServerReachability.unreachable);

    // Nothing but the window's own question looks at the server now.
    owui.chats.startServer();
    final back = told();
    await status();
    await back;
    check(await status()).equals(ServerReachability.reachable);
    check(heard).length.equals(2);
  });

  test('a server known to be gone is said to be so at once, however long it '
      'takes to answer, and one look at a time goes on behind that', () async {
    owui.chats.stopServer();
    await coreLooks();
    final held = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    // Something else answers in its place at first; whether it is well stays
    // open. Its config is asked for once however many look, so the questions
    // about that tell the looks apart.
    owui.gatewayStatus = 404;
    final asked = Completer<void>();
    final last = Completer<void>();
    final requests = <String>[];
    owui.onRequest = (request) {
      if (request == 'GET /last') return last.complete();
      // What else the app reads meanwhile is no look.
      if (request == 'GET /api/config' || request == 'GET /health') {
        requests.add(request);
      }
      if (request != 'GET /health' || asked.isCompleted) return;
      owui
        ..gatewayStatus = null
        ..hold = held.future;
      asked.complete();
    };
    owui.chats.startServer();
    for (var question = 0; question < 3; question++) {
      check(await status()).equals(ServerReachability.unreachable);
    }
    await asked.future;
    check(await status()).equals(ServerReachability.unreachable);
    // A request of the test's own comes after all of theirs.
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    unawaited(
      client
          .getUrl(Uri.parse('${owui.url}/last'))
          .then((request) => request.close())
          .then((response) => response.drain<void>(), onError: (_) {}),
    );
    await last.future;
    check(requests).deepEquals(['GET /api/config', 'GET /health']);

    owui
      ..onRequest = null
      ..hold = null;
    final found = told();
    held.complete();
    await found;
    // That look had its config from what answered at first; the next one's is
    // the server's.
    final back = told();
    await status();
    await back;
    check(await status()).equals(ServerReachability.reachable);
  });

  test('a server gone says nothing of the next account\'s', () async {
    owui.chats.stopServer();
    await coreLooks();
    check(await status()).equals(ServerReachability.unreachable);
    final other = await FakeOwuiAuthServer.start(users: _users);
    addTearDown(other.close);
    final id = await signIn(other, 'Shed');
    final next = await servers.status();
    check(next.activeServerId).equals(id);
    check(next.reachability).equals(ServerReachability.reachable);
  });

  test('what a look at one account\'s server finds late is not said of the '
      'next account\'s, gone as well', () async {
    owui.chats.stopServer();
    await coreLooks();
    final held = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    final asked = Completer<void>();
    owui
      ..hold = held.future
      ..onHeld = asked
      ..chats.startServer();
    check(await status()).equals(ServerReachability.unreachable);
    await asked.future;

    final other = await FakeOwuiAuthServer.start(users: _users);
    addTearDown(other.close);
    final id = await signIn(other, 'Shed');
    other.chats.stopServer();
    await coreLooks();
    heard.clear();

    owui.hold = null;
    held.complete();
    // By the end of a request of the test's own, the one held before it has
    // been answered.
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse('${owui.url}/last'));
    await (await request.close()).drain<void>();
    await pumpEventQueue();

    check(heard).isEmpty();
    final next = await servers.status();
    check(next.activeServerId).equals(id);
    check(next.reachability).equals(ServerReachability.unreachable);
    check(next.version).isNull();
  });

  test('without a network the server is asked: one on this computer still '
      'answers', () async {
    // Stopped meanwhile, so that no late answer says the network is there.
    owui.chats.stopServer();
    runtime.reportNetwork(online: false);
    await pumpEventQueue();
    check(runtime.container.read(isOnlineProvider)).isFalse();
    final held = Completer<void>();
    owui.hold = held.future;
    // Nothing is answered, and so known to be back, before the question is
    // there.
    owui.onRequest = (request) {
      if (request == 'GET /api/config' && !held.isCompleted) held.complete();
    };
    owui.chats.startServer();
    final asked = status();
    check(await asked).equals(ServerReachability.reachable);
  });

  test(
    'without a network after the server was gone, it is asked again',
    () async {
      owui.chats.stopServer();
      await coreLooks();
      heard.clear();
      runtime.reportNetwork(online: false);
      await pumpEventQueue();
      check(heard).length.equals(1);
      owui.chats.startServer();
      check(await status()).equals(ServerReachability.reachable);
    },
  );

  test('a window is told that the server is gone also where that comes out as '
      'the network is back', () async {
    owui.chats.stopServer();
    runtime.reportNetwork(online: false);
    await pumpEventQueue();
    check(runtime.container.read(isOnlineProvider)).isFalse();
    // Away for longer than what it answered last counts for.
    ConnectivityService.debugResetTrafficSignals();
    heard.clear();
    runtime.reportNetwork(online: true);
    await pumpEventQueue();
    await coreLooks();
    check(heard).length.equals(1);
    check(await status()).equals(ServerReachability.unreachable);
  });

  test('a page that answers in the server\'s place is still told apart from '
      'one that is gone', () async {
    owui.chats.stopServer();
    await coreLooks();
    owui.chats.startServer();
    owui.gatewayStatus = 404;
    // What the look behind the first answer finds is the next one's.
    final found = told();
    await status();
    await found;
    check(await status()).equals(ServerReachability.notOpenWebUi);
  });
}
