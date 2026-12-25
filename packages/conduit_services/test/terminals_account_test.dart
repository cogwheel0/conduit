@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart' hide addTearDown, test;
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'support/computer_graces.dart';

/// The server's own terminal ("box") behind a sign-in proxy, and the
/// Computer view of a chat's terminal, across an account change. The server
/// answers from loopback; every name in it is invented.
void main() {
  late _GatedServer server;
  late ApiService api;
  ApiService? signedIn;
  late PrimaryAccountKind primary;
  late Object account;
  late ProviderContainer container;

  setUp(() async {
    server = await _GatedServer.start();
    addTearDown(server.close);
    api = ApiService(
      serverConfig: ServerConfig(
        id: 'home',
        name: 'Home server',
        url: server.url,
        customHeaders: const <String, String>{
          'X-Gate': 'open',
          'Cookie': 'gate=pass',
        },
      ),
      workerManager: WorkerManager(),
      authToken: 'token-a',
    );
    addTearDown(api.dispose);
    signedIn = api;
    primary = PrimaryAccountKind.openWebUi;
    account = Object();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => signedIn),
        primaryAccountKindProvider.overrideWith((ref) => primary),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        computerEnabledProvider.overrideWithValue(true),
        selectedTerminalIdProvider.overrideWith(_Box.new),
      ],
    );
    addTearDown(container.dispose);
  });

  void switchAccount([ApiService? next]) {
    account = Object();
    if (next != null) {
      api = next;
      signedIn = next;
      container.invalidate(apiServiceProvider);
    }
    container.invalidate(openWebUiAuthSessionEpochProvider);
    container.read(openWebUiAuthSessionEpochProvider);
  }

  /// The Open WebUI account signs out (its session goes).
  void signOut() {
    signedIn = null;
    account = Object();
    container.invalidate(apiServiceProvider);
    container.invalidate(openWebUiAuthSessionEpochProvider);
    container.read(openWebUiAuthSessionEpochProvider);
  }

  /// The next account: another server behind its own sign-in proxy.
  Future<(ApiService, _GatedServer)> awayAccount() async {
    final away = await _GatedServer.start(gate: 'away-gate', cookie: 'away');
    addTearDown(away.close);
    final next = ApiService(
      serverConfig: ServerConfig(
        id: 'away',
        name: 'Away server',
        url: away.url,
        customHeaders: const <String, String>{
          'X-Gate': 'away-gate',
          'Cookie': 'gate=away',
        },
      ),
      workerManager: WorkerManager(),
      authToken: 'token-b',
    );
    addTearDown(next.dispose);
    return (next, away);
  }

  test("a terminal on one of the user's devices is listed as one", () async {
    // As Open WebUI 0.13.4 lists a Tether device's own terminal: no
    // address for a terminal the user owns.
    server.moreTerminals.add(<String, dynamic>{
      'id': 'tether:3f1c9a52-7d4e-4b8a-9c21-5e6f7a8b9c0d',
      'url': '',
      'name': 'Studio Mac',
      'config': <String, dynamic>{'chat_uploads': 'filesystem'},
    });
    final terminals = TerminalsService(container);
    addTearDown(terminals.dispose);

    final listed = await terminals.servers('');

    expect(
      {for (final s in listed.servers) s.name: s.device},
      <String, bool>{
        'Workbench': false,
        'Chat bench': false,
        'Studio Mac': true,
      },
    );
  });

  test(
    'a listed file has the name that is shown, and its exact path',
    () async {
      final terminals = TerminalsService(container);
      addTearDown(terminals.dispose);
      final box = await terminals.attach(const TerminalAttach(serverId: 'box'));

      final listed = await terminals.list(
        TerminalPath(handle: box.handle, path: '/srv'),
      );

      expect(listed.entries.single.name, 'report_gnp.exe');
      expect(listed.entries.single.path, '/srv/report\u202Egnp.exe');
    },
  );

  for (final (what, ask) in [
    ('read', (TerminalsService t, TerminalPath path) => t.read(path)),
    ('downloaded', (TerminalsService t, TerminalPath path) => t.download(path)),
    ('listed', (TerminalsService t, TerminalPath path) => t.list(path)),
    (
      'uploaded',
      (TerminalsService t, TerminalPath path) => t.upload(
        handle: path.handle,
        directory: '/srv/',
        name: 'tides.txt',
        bytes: const <int>[1],
      ),
    ),
    for (final op in TerminalFileOp.values)
      (
        'changed (${op.name})',
        (TerminalsService t, TerminalPath path) => t.fileAction(
          TerminalFileAction(
            handle: path.handle,
            op: op,
            path: path.path,
            destination: '/srv/neap.txt',
          ),
        ),
      ),
  ]) {
    test('of a file $what in one account session no later one is told, the '
        'same account again among them', () async {
      final terminals = TerminalsService(container);
      addTearDown(terminals.dispose);
      final box = await terminals.attach(const TerminalAttach(serverId: 'box'));
      final path = TerminalPath(handle: box.handle, path: '/srv/tides.txt');
      final hold = server.readHold = Completer<void>();

      Future<void> refused(TerminalPath path, String code) => check(
        ask(terminals, path),
      ).throws<RpcError>((e) => e.has((e) => e.code, 'code').equals(code));
      const ended = ConduitErrorCodes.sessionExpired;
      final under = refused(path, ended);
      await server.readAsked.future;
      switchAccount();
      // One asked for after the change is told the same, and after the next,
      // which has a terminal of its own.
      final after = refused(path, ended);
      final own = await terminals.attach(const TerminalAttach(serverId: 'box'));
      switchAccount();
      final later = refused(path, ended);
      hold.complete();
      await [
        under,
        after,
        later,
        refused(TerminalPath(handle: own.handle, path: '/srv/a.txt'), ended),
      ].wait;

      // Detached in its own session, it is only unknown.
      final now = await terminals.attach(const TerminalAttach(serverId: 'box'));
      await terminals.detach(now.handle);
      await refused(
        TerminalPath(handle: now.handle, path: '/srv/a.txt'),
        ConduitErrorCodes.notFound,
      );
    });
  }

  group('live terminal watches', () {
    /// A window's bus, and what the watches tell it.
    (EventBus, Stream<void>) watchedPorts() {
      final ports = StreamController<void>.broadcast();
      addTearDown(ports.close);
      final events = EventBus()
        ..attach('window', (e) {
          if (e.event == ConduitEvents.terminalChanged) ports.add(null);
        })
        ..subscribe(
          'window',
          EventSubscription(events: <String>[ConduitEvents.terminalChanged]),
        );
      return (events, ports.stream);
    }

    test('go through the sign-in proxy with its header and cookie', () async {
      final events = EventBus();
      final changed = Completer<TerminalChanged>();
      events
        ..attach('window', (e) {
          if (e.event == ConduitEvents.terminalChanged &&
              !changed.isCompleted) {
            changed.complete(TerminalChanged.fromJson(e.payload));
          }
        })
        ..subscribe(
          'window',
          EventSubscription(events: <String>[ConduitEvents.terminalChanged]),
        );
      final terminals = TerminalsService(container, events: events);
      addTearDown(terminals.dispose);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'box'),
      );
      terminals.watch(TerminalWatch(handle: attached.handle, path: '/srv'));

      // Either the watch's socket is let through and reports the ports, or
      // the proxy turns its handshake away.
      final outcome = await Future.any(<Future<Object?>>[
        changed.future,
        server.refusedSocket.future.then((_) => 'refused'),
      ]);
      check(outcome).isA<TerminalChanged>();
      check((outcome as TerminalChanged).ports)
          .isNotNull()
          .has((p) => p.single.port, 'port')
          .equals(8080);
    });

    test('go on with the server\'s settings as they are now', () async {
      final (events, ports) = watchedPorts();
      final terminals = TerminalsService(container, events: events);
      addTearDown(terminals.dispose);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'box'),
      );
      var live = ports.first;
      terminals.watch(TerminalWatch(handle: attached.handle, path: '/srv'));
      await live;
      await server.subscribed(2);
      check(server.socketGates).deepEquals(['open', 'open']);

      // The proxy asks for another header now, and the account has it.
      final changed = ApiService(
        serverConfig: api.serverConfig.copyWith(
          customHeaders: {'X-Gate': 'renewed', 'Cookie': 'gate=pass'},
        ),
        workerManager: WorkerManager(),
        authToken: 'token-a',
      );
      addTearDown(changed.dispose);
      server.gate = 'renewed';
      live = ports.first;
      signedIn = changed;
      container
        ..invalidate(apiServiceProvider)
        ..read(terminalServiceProvider);
      await live;
      await server.subscribed(4);
      check(server.socketGates.skip(2)).deepEquals(['renewed', 'renewed']);
      check(await server.eventsClosed.stream.take(2).length).equals(2);
    });

    /// A watch asked for with a client certificate that can't be read.
    Future<(TerminalsService, TerminalWatch, Stream<void>)> unopened() async {
      final (events, ports) = watchedPorts();
      final terminals = TerminalsService(container, events: events);
      addTearDown(terminals.dispose);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'box'),
      );
      final watch = TerminalWatch(handle: attached.handle, path: '/srv');
      final broken = ApiService(
        serverConfig: api.serverConfig.copyWith(
          mtlsCertificateChainPem: 'not a certificate',
          mtlsPrivateKeyPem: 'nor a key',
        ),
        workerManager: WorkerManager(),
        authToken: 'token-a',
      );
      addTearDown(broken.dispose);

      signedIn = broken;
      container.invalidate(apiServiceProvider);
      check(terminals.watch(watch).live).isFalse();
      check(server.socketGates).isEmpty();
      return (terminals, watch, ports);
    }

    test('one that could not be opened starts over once the settings are put '
        'right', () async {
      final (terminals, watch, ports) = await unopened();
      final live = ports.first;
      signedIn = api;
      container
        ..invalidate(apiServiceProvider)
        ..read(terminalServiceProvider);
      // The window does not ask again.
      await live;
      await server.subscribed(2);
      check(terminals.watch(watch).live).isTrue();
      check(server.socketGates).length.equals(2);
    });

    test('one asked for in the moment the settings are put right is opened '
        'once', () async {
      final (terminals, watch, _) = await unopened();
      signedIn = api;
      container.invalidate(apiServiceProvider);
      check(terminals.watch(watch).live).isTrue();
      await server.subscribed(2);
      terminals.dispose();
      // Both end, and no more than those were there to end.
      check(await server.eventsClosed.stream.take(2).length).equals(2);
      check(server.socketGates).length.equals(2);
    });

    for (final (what, touches)
        in <(String, void Function(TerminalsService, TerminalWatch))>[
          (
            'a watch asked for',
            (terminals, watch) =>
                check(() => terminals.watch(watch))
                    .throws<RpcError>()
                    .has((e) => e.code, 'code')
                    .equals(ConduitErrorCodes.notFound),
          ),
          ('new settings', (_, _) => container.read(terminalServiceProvider)),
        ]) {
      test(
        '$what in the moment the account changes opens none for the terminals '
        'of the one before',
        () async {
          final (next, away) = await awayAccount();
          final terminals = TerminalsService(container);
          addTearDown(terminals.dispose);
          late TerminalWatch watch;
          for (var i = 0; i < 2; i++) {
            final attached = await terminals.attach(
              const TerminalAttach(serverId: 'box'),
            );
            watch = TerminalWatch(handle: attached.handle, path: '/srv');
            terminals.watch(watch);
          }
          await server.subscribed(4);

          // Nobody has read either yet.
          signedIn = next;
          account = Object();
          container
            ..invalidate(apiServiceProvider)
            ..invalidate(openWebUiAuthSessionEpochProvider);
          touches(terminals, watch);

          check(await server.eventsClosed.stream.take(4).length).equals(4);
          await pumpEventQueue();
          check(terminals.knows(watch.handle)).isFalse();
          check(away.socketGates).isEmpty();
          check(server.socketGates).length.equals(4);
        },
      );
    }
  });

  group(
    'a terminal socket takes its address and credentials from one account',
    () {
      test('a terminal asked for another account than the one in use is '
          'refused, and no server hears of it', () async {
        final (next, away) = await awayAccount();
        final terminals = TerminalsService(container);
        addTearDown(terminals.dispose);
        const home = TerminalAttach(serverId: 'box', accountId: 'home');
        check((await terminals.attach(home)).handle).isNotEmpty();
        switchAccount(next);
        final asked = server.boxAsked;
        await check(terminals.attach(home)).throws<RpcError>(
          (it) => it
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
        );
        check((server.boxAsked, away.boxAsked)).equals((asked, 0));
      });

      test('a shell asked for as the account changes sends nothing of the next '
          "account's to the last one's server", () async {
        final (next, away) = await awayAccount();
        final terminals = TerminalsService(container);
        addTearDown(terminals.dispose);
        final attached = await terminals.attach(
          const TerminalAttach(serverId: 'box'),
        );
        final hold = Completer<void>();
        server.sessionHold = hold;
        final (window, closed) = await _windowPair();
        final tunnel = terminals.tunnel(attached.handle, window);
        await server.sessionAsked.future;
        switchAccount(next);
        hold.complete();
        await tunnel;
        check(server.socketGates).not((it) => it.contains('away-gate'));
        check(away.socketGates).isEmpty();
        check(await closed).equals(4502);
      });

      for (final what in [
        'another account',
        'its sign-out',
        'the page letting it go',
      ]) {
        test('an open shell ends with its handle, at once, on $what', () async {
          final terminals = TerminalsService(container);
          addTearDown(terminals.dispose);
          const box = TerminalAttach(serverId: 'box');
          final (first, page) = (
            (await terminals.attach(box)).handle,
            (await terminals.attach(box)).handle,
          );
          // What another handle opened takes its time to end.
          final slow = Completer<void>();
          addTearDown(slow.complete);
          terminals.whileAttached(first, () => slow.future);
          final (window, closed) = await _windowPair();
          unawaited(terminals.tunnel(page, window));
          final typing = StreamChannelController<dynamic>(sync: true);
          final spoke = typing.foreign.stream.first;
          final tunnel = terminals.tunnel(page, typing.local);
          await spoke;
          typing.foreign.sink.add(utf8.encode('ls'));
          await server.typed.firstWhere((text) => text == 'ls');

          final more = server.typed.firstWhere((text) => text == 'whoami');
          switch (what) {
            case 'another account':
              switchAccount();
            case 'its sign-out':
              signOut();
            default:
              unawaited(terminals.detach(page));
          }
          typing.foreign.sink.add(utf8.encode('whoami'));
          check(
            await Future.any([
              tunnel.then((_) => 'ended'),
              more.then((_) => 'typed into'),
            ]),
          ).equals('ended');
          // Taken back, it says so; let go, it only ends.
          final taken = what != 'the page letting it go';
          check(await closed == 4404).equals(taken);
        });
      }

      test('a direct terminal, whose key several people may use, gives a page '
          'its own new shell', () async {
        final asked = <String>[];
        final machine = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => machine.close(force: true));
        machine.listen((request) async {
          if (WebSocketTransformer.isUpgradeRequest(request)) {
            asked.add('join ${request.uri.pathSegments.last}');
            final ws = await WebSocketTransformer.upgrade(request);
            ws.listen((_) {});
            ws.add(utf8.encode('now'));
            return;
          }
          final shells = request.uri.path == '/api/terminals';
          if (shells) asked.add(request.method);
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode(switch (request.uri.path) {
              '/api/config' => {
                'features': {'terminal': true, 'events': true},
              },
              '/files/cwd' => {'cwd': '/home/bench'},
              _ when shells && request.method == 'GET' => [
                {'id': "somebody's", 'created_at': '2026-12-25T09:00:00Z'},
              ],
              _ when shells => {'id': 'mine'},
              _ => <String, Object>{},
            }),
          );
          await request.response.close();
        });
        final url = 'http://127.0.0.1:${machine.port}';
        server.settings = {
          'ui': {
            'terminalServers': [
              {'url': url, 'key': 'shared', 'name': 'Bench', 'enabled': true},
            ],
          },
        };
        final terminals = TerminalsService(container);
        addTearDown(terminals.dispose);
        final attached = await terminals.attach(TerminalAttach(serverId: url));
        for (var visit = 1; visit <= 2; visit++) {
          final window = StreamChannelController<dynamic>();
          final told = window.local.stream.first;
          unawaited(terminals.tunnel(attached.handle, window.foreign));
          check(utf8.decode(await told as List<int>)).equals('now');
          await window.local.sink.close();
        }
        check(asked).deepEquals(['POST', 'join mine', 'POST', 'join mine']);
      });

      for (final (what, events, live, refuses, lists, joins, marked) in [
        (
          'its newest live shell',
          true,
          ['s-1', 's-2'],
          null,
          1,
          [('s-2', true)],
          true,
        ),
        (
          'a new shell with none live',
          true,
          <String>[],
          null,
          1,
          [('session-1', false)],
          false,
        ),
        (
          'a new shell once the live one refuses',
          true,
          ['s-1'],
          's-1',
          1,
          [('s-1', true), ('session-1', false)],
          false,
        ),
        // It might list everyone's.
        (
          'a new shell on an older terminal',
          false,
          ['s-1'],
          null,
          0,
          [('session-1', false)],
          false,
        ),
      ]) {
        test('a page gets $what', () async {
          server
            ..events = events
            ..live = live
            ..refuses = refuses;
          final terminals = TerminalsService(container);
          addTearDown(terminals.dispose);
          final attached = await terminals.attach(
            const TerminalAttach(serverId: 'box'),
          );
          final window = StreamChannelController<dynamic>();
          final heard = <String>[];
          final told = Completer<void>();
          window.local.stream.listen((message) {
            final text = message is String
                ? message
                : utf8.decode(message as List<int>);
            heard.add(text);
            if (text == 'now') told.complete();
          });
          unawaited(terminals.tunnel(attached.handle, window.foreign));
          await told.future;

          check(server.joined).deepEquals(joins);
          check(server.listed).deepEquals([
            for (var i = 0; i < lists; i++) 'local:sidebar-terminal',
          ]);
          check(heard).deepEquals([
            if (marked) ...[
              '{"type":"replay","on":true}',
              TerminalShell.resetScreen,
              'said',
              '{"type":"replay","on":false}',
            ] else
              'said',
            'now',
          ]);
          await window.local.sink.close();
        });
      }
    },
  );

  group(
    'the Open WebUI account owns its terminals, with LibreChat in charge too',
    () {
      test('its sign-out closes its terminals and Computer views', () async {
        primary = PrimaryAccountKind.libreChat;
        container.invalidate(primaryAccountKindProvider);
        final terminals = TerminalsService(container);
        addTearDown(terminals.dispose);
        final computer = ComputerRpcService(container);
        addTearDown(computer.dispose);
        final attached = await terminals.attach(
          const TerminalAttach(serverId: 'box'),
        );
        final view = await computer.open(
          const ComputerOpen(
            chatId: 'chat-lighthouse',
            surface: ComputerSurfaceKind.desktop,
          ),
        );

        signOut();

        // The handle itself is gone, not only the account behind it.
        check(
              () => terminals.watch(
                TerminalWatch(handle: attached.handle, path: '/srv'),
              ),
            )
            .throws<RpcError>()
            .has((e) => e.code, 'code')
            .equals(ConduitErrorCodes.notFound);
        check(await _endedFor(view)).isTrue();
      });
    },
  );

  group('a terminal that needs a saved chat', () {
    test(
      'is listed for the window, and selected from a saved chat only',
      () async {
        final terminals = TerminalsService(container);
        addTearDown(terminals.dispose);
        Future<void> notFound(Future<Object?> call) => check(call)
            .throws<RpcError>(
              (e) => e
                  .has((e) => e.code, 'code')
                  .equals(ConduitErrorCodes.notFound),
            );

        final listed = await terminals.servers('');
        check(listed.servers.map((s) => (s.id, s.requiresSavedChat)))
            .deepEquals([('box', false), ('per-chat', true)]);
        check((await terminals.servers('local:draft')).servers.map((s) => s.id))
            .deepEquals(['box']);

        await notFound(terminals.select('per-chat', scopeId: 'local:draft'));
        await notFound(terminals.select('per-chat'));
        check(container.read(selectedTerminalIdProvider)).equals('box');

        final selected = await terminals.select(
          'per-chat',
          scopeId: 'chat-lighthouse',
        );
        check(selected.selectedId).equals('per-chat');
        check(container.read(selectedTerminalIdProvider)).equals('per-chat');
        // The terminal page opens it outside any chat, which it cannot be.
        await notFound(
          terminals.attach(const TerminalAttach(serverId: 'per-chat')),
        );
      },
    );
  });

  group('a terminal made per model (Open WebUI 0.13.4)', () {
    test('opens for the chat with its model, which every call names', () async {
      server.moreTerminals.add(_perModel);
      final asked = <String?>[];
      final terminals = TerminalsService(
        container,
        modelFor: (chatId) async {
          asked.add(chatId);
          return chatId == 'chat-lighthouse' ? 'nova-chat' : 'nova-new';
        },
      );
      addTearDown(terminals.dispose);

      // Attaching reads its features and its working folder.
      await terminals.attach(
        const TerminalAttach(serverId: 'per-model', scopeId: 'chat-lighthouse'),
      );
      check(server.modelIds).deepEquals(['nova-chat', 'nova-chat']);
      check(asked).contains('chat-lighthouse');

      // The page opens it outside any chat, with New Chat's model.
      server.modelIds.clear();
      await terminals.attach(const TerminalAttach(serverId: 'per-model'));
      check(server.modelIds).deepEquals(['nova-new', 'nova-new']);

      // A file a reply of another model shows is on that model's machine.
      server.modelIds.clear();
      await terminals.attach(
        const TerminalAttach(
          serverId: 'per-model',
          scopeId: 'chat-lighthouse',
          modelId: 'nova-reply',
        ),
      );
      check(server.modelIds).deepEquals(['nova-reply', 'nova-reply']);
    });

    test('a port preview of a machine is refused where the server has no '
        'port proxy (Open WebUI 0.14.2)', () async {
      server.moreTerminals.add(_perModel);
      final proxied = ProviderContainer(
        parent: container,
        overrides: [systemTerminalPortProxyProvider.overrideWithValue(false)],
      );
      addTearDown(proxied.dispose);
      final terminals = TerminalsService(
        proxied,
        modelFor: (chatId) async => 'nova-chat',
      );
      addTearDown(terminals.dispose);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'per-model', scopeId: 'chat-lighthouse'),
      );
      server.modelIds.clear();

      await check(
        terminals.previewPort(
          TerminalPortRef(handle: attached.handle, port: 5173),
        ),
      ).throws<RpcError>(
        (e) =>
            e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
      );
      // Nothing was asked of the server: it answers 403 to every proxy path.
      check(server.modelIds).isEmpty();
    });

    test('a preview opened before the server lost its port proxy is refused '
        'when asked for again', () async {
      server.moreTerminals.add(_perModel);
      var hasProxy = true;
      final proxied = ProviderContainer(
        parent: container,
        overrides: [
          systemTerminalPortProxyProvider.overrideWith((ref) => hasProxy),
        ],
      );
      addTearDown(proxied.dispose);
      final terminals = TerminalsService(
        proxied,
        modelFor: (chatId) async => 'nova-chat',
      );
      addTearDown(terminals.dispose);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'per-model', scopeId: 'chat-lighthouse'),
      );
      final port = TerminalPortRef(handle: attached.handle, port: 5173);
      await terminals.previewPort(port);

      // The version arrives, or the server is upgraded, while it is open.
      hasProxy = false;
      proxied.invalidate(systemTerminalPortProxyProvider);

      await check(terminals.previewPort(port)).throws<RpcError>(
        (e) =>
            e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
      );
    });

    test('a port preview names its model and chat on every request', () async {
      server.moreTerminals.add(_perModel);
      final terminals = TerminalsService(
        container,
        modelFor: (chatId) async => 'nova-chat',
      );
      addTearDown(terminals.dispose);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'per-model', scopeId: 'chat-lighthouse'),
      );
      server.modelIds.clear();
      server.sessionIds.clear();

      final preview = await terminals.previewPort(
        TerminalPortRef(handle: attached.handle, port: 5173),
      );
      final browser = HttpClient();
      addTearDown(() => browser.close(force: true));
      final entry =
          await (await browser.getUrl(Uri.parse(preview.url))
                ..followRedirects = false)
              .close();
      await entry.drain<void>();
      final page =
          await (await browser.getUrl(
                  Uri.parse(preview.url).replace(path: '/app.js', query: ''),
                )
                ..followRedirects = false
                ..headers.set(
                  HttpHeaders.cookieHeader,
                  entry.cookies.map((c) => '${c.name}=${c.value}').join('; '),
                ))
              .close();
      await page.drain<void>();

      // Open WebUI 0.14.1 answers 409 for a machine made per model without
      // its model, and reads the chat from the same request.
      check(page.statusCode).equals(HttpStatus.ok);
      check(server.modelIds).deepEquals(['nova-chat']);
      check(server.sessionIds).deepEquals(['chat-lighthouse']);
    });

    test(
      'an attach still out when the service stops leaves no handle',
      () async {
        server.moreTerminals.add(_perModel);
        final terminals = TerminalsService(
          container,
          modelFor: (chatId) async => 'nova-chat',
        );
        server.perModelConfigHold = Completer<void>();

        final attaching = terminals.attach(
          const TerminalAttach(
            serverId: 'per-model',
            scopeId: 'chat-lighthouse',
          ),
        );
        await server.perModelConfigAsked.future;
        await terminals.dispose();
        server.perModelConfigHold!.complete();

        await check(attaching).throws<RpcError>(
          (e) => e
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.daemonUnavailable),
        );
      },
    );

    test('is not offered where no model can run', () async {
      server.moreTerminals.add(_perModel);
      final terminals = TerminalsService(
        container,
        modelFor: (chatId) async => throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'no model this chat can run with',
        ),
      );
      addTearDown(terminals.dispose);

      check(
        (await terminals.servers('chat-lighthouse')).servers.map((s) => s.id),
      ).not((it) => it.contains('per-model'));
      // The window's own list: the page and a new chat leave it out.
      check(
        await _windowList(terminals),
      ).deepEquals([('box', false), ('per-chat', true), ('per-model', true)]);
      await check(
        terminals.attach(
          const TerminalAttach(
            serverId: 'per-model',
            scopeId: 'chat-lighthouse',
          ),
        ),
      ).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
      check(server.modelIds).isEmpty();
    });

    test('a model list that cannot be read leaves out only it', () async {
      server.moreTerminals.add(_perModel);
      final terminals = TerminalsService(
        container,
        modelFor: (chatId) async =>
            throw const SocketException('No route to host'),
      );
      addTearDown(terminals.dispose);

      check(
        (await terminals.servers('chat-lighthouse')).servers.map((s) => s.id),
      ).deepEquals(['box', 'per-chat']);
      check(
        await _windowList(terminals),
      ).deepEquals([('box', false), ('per-chat', true), ('per-model', true)]);
      final attached = await terminals.attach(
        const TerminalAttach(serverId: 'box', scopeId: 'chat-lighthouse'),
      );
      check(attached.handle).isNotEmpty();
      check(server.modelIds).isEmpty();
    });

    test('a lookup the session ended surfaces as that', () async {
      server.moreTerminals.add(_perModel);
      final terminals = TerminalsService(
        container,
        // As `ModelsService.modelFor` ends once the account changed.
        modelFor: (chatId) async => throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          args: <String, String>{'reason': 'account'},
          debugMessage: 'the account changed before the model in use is read',
        ),
      );
      addTearDown(terminals.dispose);

      for (final scope in ['', 'chat-lighthouse']) {
        await check(because: scope, terminals.servers(scope)).throws<RpcError>(
          (e) => e
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
        );
      }
    });

    test('an account change mid-lookup acts for no account', () async {
      server.moreTerminals.add(_perModel);
      final acts = <String, Future<Object?> Function(TerminalsService)>{
        'select': (t) => t.select('per-model', scopeId: 'chat-lighthouse'),
        'attach': (t) => t.attach(
          const TerminalAttach(
            serverId: 'per-model',
            scopeId: 'chat-lighthouse',
          ),
        ),
      };
      for (final MapEntry(key: name, value: act) in acts.entries) {
        final (next, away) = await awayAccount();
        away.moreTerminals.add(_perModel);
        final asked = Completer<void>();
        final answer = Completer<String>();
        final terminals = TerminalsService(
          container,
          modelFor: (chatId) {
            asked.complete();
            return answer.future;
          },
        );
        addTearDown(terminals.dispose);

        final acting = act(terminals);
        await asked.future;
        switchAccount(next);
        answer.complete('nova-chat');

        await check(because: name, acting).throws<RpcError>(
          (e) => e
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
        );
        check(
          because: name,
          container.read(selectedTerminalIdProvider),
        ).equals('box');
        check(because: name, away.writes).isEmpty();
        check(because: name, away.modelIds).isEmpty();
      }
    });

    test("a saved chat keeps one New Chat can't use", () async {
      server.moreTerminals.add(_perModel);
      final terminals = TerminalsService(
        container,
        modelFor: (chatId) async => chatId == 'chat-lighthouse'
            ? 'nova-chat'
            : throw const RpcError(
                code: ConduitErrorCodes.unsupported,
                debugMessage: 'no model this chat can run with',
              ),
      );
      addTearDown(terminals.dispose);

      // The composer of a saved chat offers it from the window's own list,
      // for that chat's own model; the page and a new chat don't.
      check(
        await _windowList(terminals),
      ).deepEquals([('box', false), ('per-chat', true), ('per-model', true)]);
      final selected = await terminals.select(
        'per-model',
        scopeId: 'chat-lighthouse',
      );
      check(selected.selectedId).equals('per-model');
      await terminals.attach(
        const TerminalAttach(serverId: 'per-model', scopeId: 'chat-lighthouse'),
      );
      check(server.modelIds).deepEquals(['nova-chat', 'nova-chat']);
    });
  });

  group('Computer views belong to the account they opened under', () {
    const chat = 'chat-lighthouse';

    test(
      'an account change closes the view and refuses its shortcuts',
      () async {
        final computer = ComputerRpcService(container);
        addTearDown(computer.dispose);
        final view = await computer.open(
          const ComputerOpen(
            chatId: chat,
            surface: ComputerSurfaceKind.desktop,
          ),
        );
        check(view.state).equals(ComputerViewState.live);
        await computer.shortcut(
          ComputerShortcut(handle: view.handle!, key: 'Ctrl+S'),
        );
        check(server.shortcuts).length.equals(1);

        switchAccount();

        await check(
          computer.shortcut(
            ComputerShortcut(handle: view.handle!, key: 'Ctrl+S'),
          ),
        ).throws<RpcError>();
        check(server.shortcuts).length.equals(1);
        // The relay is gone with the view: a viewer that comes to its address
        // is told the view ended, and reaches nothing.
        check(await _endedFor(view)).isTrue();
      },
    );

    test('an open that the account change overtakes makes no view', () async {
      final computer = ComputerRpcService(container);
      addTearDown(computer.dispose);
      final hold = Completer<void>();
      server.desktopHold = hold;
      final open = computer.open(
        const ComputerOpen(chatId: chat, surface: ComputerSurfaceKind.desktop),
      );
      await server.desktopAsked.future;
      switchAccount();
      hold.complete();
      await check(open).throws<RpcError>(
        (e) => e
            .has((e) => e.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
    });

    test('a new tab asked for as the account changes is not made', () async {
      final (next, _) = await awayAccount();
      final computer = ComputerRpcService(container);
      addTearDown(computer.dispose);
      final hold = Completer<void>();
      server.settingsHold = hold;
      final open = computer.open(
        const ComputerOpen(
          chatId: chat,
          surface: ComputerSurfaceKind.browser,
          newTab: true,
        ),
      );
      await server.settingsAsked.future;
      switchAccount(next);
      hold.complete();
      await check(open).throws<RpcError>(
        (e) => e
            .has((e) => e.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
      check(server.writes).isEmpty();
    });

    test('a token renewed for the session keeps the view; another session '
        'closes it', () async {
      final first = _sessionToken('session-a', 1);
      api.updateAuthToken(first);
      final tokens = NotifierProvider<_Token, String>(() => _Token(first));
      final renewing = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => api),
          primaryAccountKindProvider.overrideWith(
            (ref) => PrimaryAccountKind.openWebUi,
          ),
          isAuthenticatedProvider2.overrideWithValue(true),
          authTokenProvider3.overrideWith((ref) => ref.watch(tokens)),
          currentUserProvider2.overrideWith((ref) => null),
          computerEnabledProvider.overrideWithValue(true),
          selectedTerminalIdProvider.overrideWith(_Box.new),
        ],
      );
      addTearDown(renewing.dispose);
      final computer = ComputerRpcService(renewing);
      addTearDown(computer.dispose);
      final view = await computer.open(
        const ComputerOpen(chatId: chat, surface: ComputerSurfaceKind.desktop),
      );
      final shortcut = ComputerShortcut(handle: view.handle!, key: 'Ctrl+S');

      renewing.read(tokens.notifier).set(_sessionToken('session-a', 2));
      await pumpEventQueue();
      await computer.shortcut(shortcut);
      check(server.shortcuts).length.equals(1);

      renewing.read(tokens.notifier).set(_sessionToken('session-b', 2));
      await pumpEventQueue();
      await check(computer.shortcut(shortcut)).throws<RpcError>();
      check(server.shortcuts).length.equals(1);
    });

    test('nothing opens once the service is shut down', () async {
      final computer = ComputerRpcService(container);
      final hold = Completer<void>();
      server.desktopHold = hold;
      final open = computer.open(
        const ComputerOpen(chatId: chat, surface: ComputerSurfaceKind.desktop),
      );
      await server.desktopAsked.future;
      await computer.dispose();
      hold.complete();
      await check(open).throws<RpcError>();
    });
  });
}

/// The list the window keeps for the page and the composer
/// (`terminal.servers` with no chat): each terminal, and whether only a
/// saved chat may use it.
Future<List<(String, bool)>> _windowList(TerminalsService terminals) async => [
  for (final server in (await terminals.servers('')).servers)
    (server.id, server.requiresSavedChat),
];

/// Open WebUI 0.13.4's template that makes a machine per model.
const _perModel = <String, dynamic>{
  'id': 'per-model',
  'name': 'Model bench',
  'template_id': 'bench-model',
  'scope': 'model',
};

final class _Token extends Notifier<String> {
  _Token(this.initial);

  final String initial;

  @override
  String build() => initial;

  void set(String token) => state = token;
}

/// An Open WebUI 0.14.2 access token for [session], unsigned.
String _sessionToken(String session, int exp) {
  String segment(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  return '${segment({'alg': 'HS256'})}.'
      '${segment({'id': 'user-1', 'sid': session, 'typ': 'session', 'exp': exp})}'
      '.signature';
}

final class _Box extends SelectedTerminalId {
  @override
  String? build() => 'box';
}

/// Open WebUI behind a sign-in proxy: every request, sockets included, must
/// carry the proxy's header and cookie, or the proxy answers 401.
final class _GatedServer {
  _GatedServer._(this._server, this.gate, this._cookie);

  /// The header the proxy asks for.
  String gate;
  final String _cookie;

  /// The proxy header every socket handshake came with (or null).
  final List<String?> socketGates = <String?>[];

  /// The paths of the requests that would change the terminal (POST, PATCH,
  /// DELETE), except a shell's session.
  final List<String> writes = <String>[];
  final Completer<void> sessionAsked = Completer<void>();

  /// Whether the terminal has the `/events` socket (0.15.0 and later).
  bool events = true;

  /// The account's live shells, oldest first, and one that is in use.
  List<String> live = <String>[];
  String? refuses;

  /// The sessions a list of shells was asked for, and the shells joined,
  /// with whether as one that went on.
  final List<String?> listed = <String?>[];
  final List<(String, bool)> joined = <(String, bool)>[];

  /// What is typed into any of the shells.
  Stream<String> get typed => _typed.stream;
  final StreamController<String> _typed = StreamController<String>.broadcast();
  final Completer<void> settingsAsked = Completer<void>();
  Map<String, dynamic> settings = <String, dynamic>{
    'ui': <String, dynamic>{},
  };
  Completer<void>? sessionHold;
  final Completer<void> readAsked = Completer<void>();
  Completer<void>? readHold;
  Completer<void>? settingsHold;
  final Completer<void> perModelConfigAsked = Completer<void>();
  Completer<void>? perModelConfigHold;

  /// Done once [count] events sockets have subscribed.
  Future<void> subscribed(int count) =>
      (_subscribed[count] ??= Completer<void>()).future;
  final Map<int, Completer<void>> _subscribed = <int, Completer<void>>{};
  int _subscriptions = 0;

  /// An events socket that ended, kept for a test that asks later.
  final StreamController<void> eventsClosed = StreamController<void>();

  final HttpServer _server;
  final Completer<void> refusedSocket = Completer<void>();
  final Completer<void> desktopAsked = Completer<void>();
  final List<Object?> shortcuts = <Object?>[];
  Completer<void>? desktopHold;

  /// Terminals listed after the server's own ("box").
  final List<Map<String, dynamic>> moreTerminals = <Map<String, dynamic>>[];

  /// The model each call to the per-model terminal named
  /// (`X-Machine-Model-Id`, as Open WebUI 0.14.1 reads it), in order.
  final List<String?> modelIds = <String?>[];

  /// The chat scope each of those calls named (`X-Session-Id`), in order.
  final List<String?> sessionIds = <String?>[];

  /// The requests made to the terminal "box".
  int boxAsked = 0;

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_GatedServer> start({
    String gate = 'open',
    String cookie = 'pass',
  }) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _GatedServer._(http, gate, cookie);
    http.listen((request) => unawaited(server._handle(request)));
    return server;
  }

  Future<void> close() => _server.close(force: true);

  bool _let(HttpRequest request) =>
      request.headers.value('x-gate') == gate &&
      request.cookies.any((c) => c.name == 'gate' && c.value == _cookie);

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    final socket = WebSocketTransformer.isUpgradeRequest(request);
    if (path.startsWith('/api/v1/terminals/box/')) boxAsked++;
    if (socket) socketGates.add(request.headers.value('x-gate'));
    if (!_let(request)) {
      if (socket && !refusedSocket.isCompleted) refusedSocket.complete();
      response.statusCode = HttpStatus.unauthorized;
      await response.close();
      return;
    }
    if (socket && path == '/api/v1/terminals/box/events') {
      final ws = await WebSocketTransformer.upgrade(request);
      ws.listen((message) {
        final frame = jsonDecode(message as String) as Map<String, dynamic>;
        if (frame['type'] != 'subscribe') return;
        (_subscribed[++_subscriptions] ??= Completer<void>()).complete();
        if (frame['ports'] == true) {
          ws.add(
            jsonEncode(<String, dynamic>{
              'type': 'ports:change',
              'ports': <Map<String, dynamic>>[
                <String, dynamic>{'port': 8080, 'pid': 7, 'process': 'web'},
              ],
            }),
          );
        }
      }, onDone: () => eventsClosed.add(null));
      return;
    }
    const shells = '/api/v1/terminals/box/api/terminals';
    if (socket && path.startsWith('$shells/')) {
      final ws = await WebSocketTransformer.upgrade(request);
      final id = path.substring(shells.length + 1);
      ws.listen((message) {
        if (message is! String) {
          return _typed.add(utf8.decode(message as List<int>));
        }
        final frame = jsonDecode(message) as Map<String, dynamic>;
        if (frame['type'] != 'auth') return;
        joined.add((id, frame['resume'] == true));
        if (id == refuses) return unawaited(ws.close(4009, 'in use'));
        void say(int start, int end, String text) {
          if (frame['resume'] == true) {
            ws.add(jsonEncode({'type': 'output', 'start': start, 'end': end}));
          }
          ws.add(utf8.encode(text));
        }

        say(0, 4, 'said');
        say(4, 7, 'now');
      });
      return;
    }
    if (request.method == 'GET' && path == shells) {
      listed.add(request.headers.value('x-session-id'));
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(<Map<String, Object>>[
          for (final (n, id) in live.indexed)
            {'id': id, 'created_at': '2026-12-25T09:0$n:00Z', 'pid': n},
        ]),
      );
      await response.close();
      return;
    }
    const files = '/api/v1/terminals/box/files/';
    if (path.startsWith(files) && path != '${files}cwd') {
      if (!readAsked.isCompleted) readAsked.complete();
      await readHold?.future;
    }
    if (path == '${files}list') {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(<String, dynamic>{
          'entries': <Map<String, dynamic>>[
            <String, dynamic>{'name': 'report\u202Egnp.exe', 'type': 'file'},
          ],
        }),
      );
      await response.close();
      return;
    }
    const perModel = '/api/v1/terminals/per-model/';
    if (path.startsWith(perModel)) {
      modelIds.add(request.headers.value('x-machine-model-id'));
      sessionIds.add(request.headers.value('x-session-id'));
      if (path.endsWith('/api/config')) {
        if (!perModelConfigAsked.isCompleted) perModelConfigAsked.complete();
        await perModelConfigHold?.future;
      }
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(switch (path.substring(perModel.length)) {
          'api/config' => <String, dynamic>{
            'features': <String, dynamic>{'terminal': true},
          },
          'files/cwd' => <String, dynamic>{'cwd': '/home/bench'},
          _ => <String, dynamic>{},
        }),
      );
      await response.close();
      return;
    }
    if (request.method != 'GET' &&
        path != '/api/v1/terminals/box/api/terminals') {
      writes.add(path);
    }
    Object? body;
    switch ((request.method, path)) {
      case ('GET', '/api/v1/users/user/settings'):
        if (!settingsAsked.isCompleted) settingsAsked.complete();
        await settingsHold?.future;
        body = settings;
      case ('POST', '/api/v1/terminals/box/api/terminals'):
        if (!sessionAsked.isCompleted) sessionAsked.complete();
        await sessionHold?.future;
        body = <String, dynamic>{'id': 'session-1'};
      case ('POST', '/api/v1/users/user/settings/update'):
        body = <String, dynamic>{};
      case ('GET', '/api/v1/terminals/'):
        body = <Map<String, dynamic>>[
          <String, dynamic>{'id': 'box', 'name': 'Workbench'},
          // Open WebUI 0.13.4's template that gives each saved chat its own
          // machine.
          <String, dynamic>{
            'id': 'per-chat',
            'name': 'Chat bench',
            'template_id': 'bench',
            'scope': 'chat',
          },
          ...moreTerminals,
        ];
      case ('GET', '/api/v1/terminals/box/api/config'):
        body = <String, dynamic>{
          'features': <String, dynamic>{
            'terminal': false,
            if (events) 'events': true,
          },
        };
      case (
        'GET',
        '/api/v1/terminals/box/files/read' ||
            '/api/v1/terminals/box/files/view',
      ):
        body = <String, dynamic>{'content': 'High water'};
      case (
        'POST' || 'DELETE',
        '/api/v1/terminals/box/files/mkdir' ||
            '/api/v1/terminals/box/files/move' ||
            '/api/v1/terminals/box/files/delete' ||
            '/api/v1/terminals/box/files/upload',
      ):
        body = <String, dynamic>{};
      case ('GET', '/api/v1/terminals/box/desktop'):
        if (!desktopAsked.isCompleted) desktopAsked.complete();
        await desktopHold?.future;
        body = <String, dynamic>{'transport': 'frames'};
      case ('POST', '/api/v1/terminals/box/desktop/action'):
        writes.remove(path);
        shortcuts.add(jsonDecode(await utf8.decoder.bind(request).join()));
        body = <String, dynamic>{};
      default:
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
    }
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }
}

/// A window's socket to the daemon: the daemon's end, and the close code
/// the window's end sees.
Future<(WebSocketChannel, Future<int?>)> _windowPair() async {
  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => http.close(force: true));
  final daemonSide = Completer<WebSocketChannel>();
  http.listen((request) async {
    daemonSide.complete(
      IOWebSocketChannel(await WebSocketTransformer.upgrade(request)),
    );
  });
  final viewer = await WebSocket.connect('ws://127.0.0.1:${http.port}');
  addTearDown(viewer.close);
  final closed = Completer<int?>();
  viewer.listen(
    (_) {},
    onError: (Object _) {},
    onDone: () => closed.complete(viewer.closeCode),
  );
  return (await daemonSide.future, closed.future);
}

/// Whether a viewer that comes to [view]'s address is told the view has
/// ended ([ComputerSocketRelay.endedCloseCode]), as a daemon view's relay
/// answers one for a while once it ends. Refused is not told: a Mac window
/// still loading would reconnect for ever.
Future<bool> _endedFor(ComputerView view) async {
  try {
    final socket = await WebSocket.connect(
      view.streamUrl!,
      headers: <String, String>{'origin': 'http://127.0.0.1'},
    );
    await socket.drain<void>().catchError((Object _) {});
    return socket.closeCode == ComputerSocketRelay.endedCloseCode;
  } on Object {
    return false;
  }
}
