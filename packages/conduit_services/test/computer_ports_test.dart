@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart' hide addTearDown, test;

import 'support/computer_graces.dart';

/// A terminal's listening ports on the Mac: a preview where the server has
/// its port proxy, else (Open WebUI 0.14.2) the machine's own browser in the
/// Computer view. The server answers from loopback; every name is invented.
void main() {
  late _Server server;
  late ProviderContainer container;
  late TerminalsService terminals;
  late ComputerRpcService computer;
  late Object account;
  late bool setting;

  /// What the account's client began to ask, in order, as it began.
  late List<String> began;

  /// Turns the Computer setting (Settings › Chats) on or off.
  void turn(bool on) {
    setting = on;
    container.invalidate(computerEnabledProvider);
    container.read(computerEnabledProvider);
  }

  /// [cached]: the version the app's saved config answers before the
  /// server is read again; [_same] for [version], [_none] for nothing saved.
  Future<void> start({
    String? version,
    String? cached = _same,
    bool browser = true,
    bool computerOn = false,
  }) async {
    setting = computerOn;
    server = await _Server.start(browser: browser);
    addTearDown(server.close);
    final api = ApiService(
      serverConfig: ServerConfig(id: 'home', name: 'Home', url: server.url),
      workerManager: WorkerManager(),
      authToken: 'token-a',
    );
    addTearDown(api.dispose);
    began = <String>[];
    api.dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          began.add(options.path);
          handler.next(options);
        },
      ),
    );
    account = Object();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        primaryAccountKindProvider.overrideWith(
          (ref) => PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        // Off unless asked: a pane's port opens with it off too.
        computerEnabledProvider.overrideWith((ref) => setting),
        activeServerProvider.overrideWith(
          (ref) async =>
              ServerConfig(id: 'home', name: 'Home', url: server.url),
        ),
        backendConfigProvider.overrideWith(
          () => _Config(
            BackendConfig(version: version, serverId: 'home'),
            first: switch (cached) {
              _same => BackendConfig(version: version, serverId: 'home'),
              _none => null,
              _ => BackendConfig(version: cached, serverId: 'home'),
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    await container.read(backendConfigProvider.future);
    terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
    computer = ComputerRpcService(container, terminals: terminals);
    addTearDown(computer.dispose);
  }

  Future<String> attach([String serverId = 'bench']) async =>
      (await terminals.attach(TerminalAttach(serverId: serverId))).handle;

  test("a port opens in what the server version and the machine's browser "
      'allow', () async {
    for (final (version, cached, browser, serverId, expected) in [
      ('0.14.2', _same, true, 'bench', TerminalPortsOpen.computer),
      ('0.15.0', _same, true, 'bench', TerminalPortsOpen.computer),
      ('0.14.2', _same, false, 'bench', TerminalPortsOpen.listed),
      ('0.14.1', _same, true, 'bench', TerminalPortsOpen.preview),
      (null, _same, true, 'bench', TerminalPortsOpen.preview),
      // Saved before a fresh sign-in read it, or before an upgrade.
      ('0.14.2', _none, true, 'bench', TerminalPortsOpen.computer),
      ('0.14.2', '0.14.1', true, 'bench', TerminalPortsOpen.computer),
      // A direct terminal's own port proxy is not Open WebUI's.
      ('0.14.2', _same, false, _Server.directId, TerminalPortsOpen.preview),
    ]) {
      await start(version: version, cached: cached, browser: browser);
      final attached = await terminals.attach(
        TerminalAttach(serverId: serverId.replaceAll('{url}', server.url)),
      );
      check(
        because: '$version (saved $cached), browser $browser, $serverId',
        attached.portsOpenIn,
      ).equals(expected);
      if (expected == TerminalPortsOpen.preview) {
        final preview = await terminals.previewPort(
          TerminalPortRef(handle: attached.handle, port: 5173),
        );
        check(preview.url).startsWith('http://127.0.0.1:');
        check(preview.server).startsWith(server.url);
      }
    }
  });

  test("a port opens a new tab at its address in the machine's browser, "
      "in the terminal's own scope", () async {
    await start(version: '0.14.2');
    final handle = await attach();

    final view = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        port: 5173,
      ),
    );

    check(view.state).equals(ComputerViewState.live);
    check(view.tabId).equals('tab-new');
    check(view.streamUrl).isNotNull().startsWith('ws://127.0.0.1:');
    check(server.created).deepEquals([
      {'url': 'http://localhost:5173/'},
    ]);
    // The pane's scope is no saved chat, so its browser names none.
    check(server.sessionIds.toSet()).deepEquals({null});

    // The same port again watches the same tab: none is made.
    await computer.close(view.handle!);
    final again = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        port: 5173,
      ),
    );
    check(again.tabId).equals('tab-new');
    check(server.created).length.equals(1);

    await computer.closeTab(
      ComputerTabRef(terminalHandle: handle, tabId: 'tab-new'),
    );
    check(server.closed).deepEquals(['tab-new']);
    // With its tab closed, the window's browser opens empty (where New Tab
    // makes one) without a tab listing, which Open Terminal 0.19 lacks.
    final asked = server.browserRequests.length;
    final empty = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
      ),
    );
    check(empty.state).equals(ComputerViewState.empty);
    check(server.browserRequests.skip(asked)).isEmpty();
    final status = await computer.status('', terminalHandle: handle);
    check(status.browser).isTrue();
  });

  test(
    "a port's view ends with its window's close, its handle, or the "
    'service, and one finishing after its handle publishes nothing',
    () async {
      await start(version: '0.14.2');
      ComputerOpen port(String handle) => ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        port: 5173,
      );
      Future<void> ended(ComputerView view) async =>
          check(await _serves(view)).isFalse();

      // The window closes it.
      final handle = await attach();
      final closed = await computer.open(port(handle));
      await computer.close(closed.handle!);
      await ended(closed);

      // Detaching the pane ends its view.
      final detached = await computer.open(port(handle));
      await terminals.detach(handle);
      await ended(detached);

      // The service stopping ends what it opened.
      final other = ComputerRpcService(container, terminals: terminals);
      final stopped = await other.open(port(await attach()));
      await other.dispose();
      await ended(stopped);

      // Detached while its tab is being made: nothing is published.
      final late = await attach();
      final hold = server.hold('POST');
      final open = computer.open(port(late));
      await server.asked('POST');
      await terminals.detach(late);
      hold.complete();
      await check(open).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
      // The tab it made has no view: it is closed again.
      check(server.closed).length.equals(1);

      // So is a tab New Tab made for a pane that went meanwhile.
      turn(true);
      Future<ComputerView> newTab(String pane) => computer.open(
        ComputerOpen(
          terminalHandle: pane,
          surface: ComputerSurfaceKind.browser,
          newTab: true,
        ),
      );
      final gone = await attach();
      final making = server.hold('POST');
      final made = newTab(gone);
      await server.asked('POST');
      await terminals.detach(gone);
      making.complete();
      await check(made).throws<RpcError>();
      check(server.closed).length.equals(2);

      // Its account changed as well before the open finished: nothing goes
      // to the last account's machine, the cleanup included.
      final switched = await attach();
      final held = server.hold('POST');
      final lost = newTab(switched);
      await server.asked('POST');
      await terminals.detach(switched);
      account = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      container.read(openWebUiAuthSessionEpochProvider);
      held.complete();
      await check(lost).throws<RpcError>();
      check(server.closed).length.equals(2);
    },
  );

  test('two opens of one port at once make one tab', () async {
    await start(version: '0.14.2');
    final handle = await attach();
    final request = ComputerOpen(
      terminalHandle: handle,
      surface: ComputerSurfaceKind.browser,
      port: 5173,
    );
    final hold = server.hold('POST');
    final first = computer.open(request);
    final second = computer.open(request);
    await server.asked('POST');
    hold.complete();
    final views = await Future.wait([first, second]);
    check(server.created).length.equals(1);
    check(views.map((v) => v.tabId).toSet()).deepEquals({'tab-new'});
  });

  test('an open waiting behind another sends nothing once its account or '
      'pane has gone, and a tab made for a gone pane is closed', () async {
    for (final (lost, code, after) in [
      (
        'account',
        ConduitErrorCodes.sessionExpired,
        // The first's new tab is not activated once another account is in
        // use, nor closed: nothing more goes to the last account.
        <String>[],
      ),
      (
        'pane',
        ConduitErrorCodes.notFound,
        // The first's new tab is not activated once its pane has gone, and
        // is closed again.
        ['browser/sessions/tab-new'],
      ),
    ]) {
      await start(version: '0.14.2');
      final handle = await attach();
      final request = ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        port: 5173,
      );
      final hold = server.hold('POST');
      final first = computer.open(request);
      final second = computer.open(request);
      await server.asked('POST');
      if (lost == 'account') {
        account = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
        container.read(openWebUiAuthSessionEpochProvider);
      } else {
        await terminals.detach(handle);
      }
      final asked = server.browserRequests.length;
      hold.complete();
      await Future.wait([
        check(first).throws<RpcError>(),
        check(second)
            .throws<RpcError>((e) => e.has((e) => e.code, 'code').equals(code)),
      ]);
      check(
        because: lost,
        server.browserRequests.skip(asked),
      ).deepEquals(after);
      check(
        because: lost,
        server.closed,
      ).deepEquals(lost == 'pane' ? ['tab-new'] : <String>[]);
    }
  });

  test('Retry of a named tab does not activate it once its account or pane '
      'has gone, or the setting it needs went off, nor shows anything of it '
      'once the setting went off during its activation', () async {
    for (final lost in ['account', 'pane', 'setting']) {
      await start(version: '0.14.2', computerOn: true);
      final handle = await attach();
      final made = await computer.open(
        ComputerOpen(
          terminalHandle: handle,
          surface: ComputerSurfaceKind.browser,
          newTab: true,
        ),
      );
      final hold = server.hold('GET');
      // Retry or Reconnect names the tab it showed last.
      final retry = computer.open(
        ComputerOpen(
          terminalHandle: handle,
          surface: ComputerSurfaceKind.browser,
          tabId: made.tabId,
        ),
      );
      await server.asked('GET');
      if (lost == 'account') {
        account = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
        container.read(openWebUiAuthSessionEpochProvider);
      } else if (lost == 'pane') {
        await terminals.detach(handle);
      } else {
        // A new tab, not a port's: shown only with the setting on.
        turn(false);
      }
      final activated = server.activated.length;
      hold.complete();
      if (lost == 'account') {
        await check(retry).throws<RpcError>(
          (e) => e
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
        );
      } else if (lost == 'setting') {
        check((await retry).state).equals(ComputerViewState.empty);
      } else {
        // A gone pane's window shows nothing either way.
        await retry.then<void>((_) {}, onError: (Object _) {});
      }
      check(because: lost, server.activated.skip(activated)).isEmpty();
    }

    // Off while its activation is under way, which leaves it waiting to be
    // taken over: the window gets nothing of it.
    await start(version: '0.14.2', computerOn: true);
    final handle = await attach();
    final made = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        newTab: true,
      ),
    );
    final activating = server.hold('PATCH');
    server.activationMode = 'proxy';
    final retry = computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        tabId: made.tabId,
      ),
    );
    await server.asked('PATCH');
    turn(false);
    activating.complete();
    final view = await retry;
    check(view.state).equals(ComputerViewState.empty);
    check(view.tabId).isNull();
    check(view.url).isEmpty();
  });

  test("a named Retry of a port's tab closed while its relay starts needs "
      'the setting from then on: refused with it off, and ended when it goes '
      'off', () async {
    for (final on in [false, true]) {
      await start(version: '0.14.2', computerOn: on);
      final handle = await attach();
      const browser = ComputerSurfaceKind.browser;
      final port = await computer.open(
        ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
      );
      final starting = Completer<void>();
      final release = Completer<void>();
      // Retry or Reconnect names the tab it showed last.
      final retry = IOOverrides.runWithIOOverrides(
        () => computer.open(
          ComputerOpen(
            terminalHandle: handle,
            surface: browser,
            tabId: port.tabId,
          ),
        ),
        _HeldBind(starting, release.future),
      );
      await starting.future;
      // Its window's Close Tab: no longer the port's.
      await computer.closeTab(
        ComputerTabRef(terminalHandle: handle, tabId: port.tabId!),
      );
      release.complete();
      if (!on) {
        await check(retry).throws<RpcError>(
          (e) => e
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.unsupported),
        );
        continue;
      }
      final view = await retry;
      check(view.state).equals(ComputerViewState.live);
      Future<bool> reachable() => _serves(view);

      check(await reachable()).isTrue();
      turn(false);
      await pumpEventQueue();
      check(await reachable()).isFalse();
    }
  });

  test("a chat's Browser open whose Computer setting goes off while its "
      "terminal is found asks the machine nothing", () async {
    await start(version: '0.14.2', computerOn: true);
    container.read(selectedTerminalIdProvider.notifier).set('bench');
    final asked = server.browserRequests.length;
    final finding = server.hold('MACHINES');
    final opening = computer.open(
      const ComputerOpen(
        chatId: 'saved-chat',
        surface: ComputerSurfaceKind.browser,
      ),
    );
    await server.asked('MACHINES');
    turn(false);
    finding.complete();
    await check(opening).throws<RpcError>();
    check(server.browserRequests.skip(asked)).isEmpty();
  });

  test("a chat's Computer status, or a tab's close, whose setting goes off "
      'while its terminal is found asks the machine nothing', () async {
    for (final call in ['status', 'close']) {
      await start(version: '0.14.2', computerOn: true);
      container.read(selectedTerminalIdProvider.notifier).set('bench');
      final made = await computer.open(
        const ComputerOpen(
          chatId: 'saved-chat',
          surface: ComputerSurfaceKind.browser,
          newTab: true,
        ),
      );
      final before = began.length;
      final finding = server.hold('MACHINES');
      final asking = call == 'status'
          ? computer.status('saved-chat')
          : computer.closeTab(
              ComputerTabRef(chatId: 'saved-chat', tabId: made.tabId!),
            );
      await server.asked('MACHINES');
      turn(false);
      finding.complete();
      if (call == 'status') {
        check((await asking as ComputerStatus).enabled).isFalse();
      } else {
        await check(asking).throws<RpcError>();
      }
      check(
        because: call,
        began.skip(before).where((path) => path.contains('/machines/bench/')),
      ).isEmpty();
    }
  });

  test("turning Computer off ends an open chat view, for good; a pane's port "
      'view goes on', () async {
    await start(version: '0.14.2', computerOn: true);
    container.read(selectedTerminalIdProvider.notifier).set('bench');
    final handle = await attach();
    const browser = ComputerSurfaceKind.browser;
    final chat = await computer.open(
      const ComputerOpen(chatId: 'saved-chat', surface: browser, newTab: true),
    );
    final port = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    // Whether a viewer can still reach the view's relay.
    Future<bool> reachable(ComputerView view) => _serves(view);

    check(await reachable(chat)).isTrue();
    turn(false);
    await pumpEventQueue();
    check(
      because: "a chat's view needs Computer",
      await reachable(chat),
    ).isFalse();
    // Told so, not refused: a Mac window still loading shows it ended.
    check(await _told(chat)).isTrue();
    check(because: "a port's view does not", await reachable(port)).isTrue();
  });

  test("a chat's Computer status with no terminal found, whose setting went "
      'off meanwhile, answers off', () async {
    await start(version: '0.14.2', computerOn: true);
    // A selection the machine list does not have.
    container.read(selectedTerminalIdProvider.notifier).set('gone-machine');
    final finding = server.hold('MACHINES');
    final asking = computer.status('saved-chat');
    await server.asked('MACHINES');
    turn(false);
    finding.complete();
    check((await asking).enabled).isFalse();
  });

  test("a key sent to an open chat view once Computer is off reaches no "
      'machine', () async {
    await start(version: '0.14.2', computerOn: true);
    container.read(selectedTerminalIdProvider.notifier).set('bench');
    final view = await computer.open(
      const ComputerOpen(
        chatId: 'saved-chat',
        surface: ComputerSurfaceKind.browser,
        newTab: true,
      ),
    );
    turn(false);
    final before = began.length;
    await check(
      computer.shortcut(ComputerShortcut(handle: view.handle!, key: 'Escape')),
    ).throws<RpcError>();
    check(began.skip(before).where((path) => path.contains('/machines/bench/')))
        .isEmpty();
  });

  test("an open chat Browser view's heartbeat renews nothing once Computer is "
      "off; a pane's port view's goes on", () async {
    for (final pane in [false, true]) {
      await start(version: '0.14.2', computerOn: true);
      container.read(selectedTerminalIdProvider.notifier).set('bench');
      final handle = await attach();
      const browser = ComputerSurfaceKind.browser;
      // The view's heartbeat, fired by hand rather than after 45 seconds.
      void Function()? beat;
      final view = await runZoned(
        () => computer.open(
          pane
              ? ComputerOpen(
                  terminalHandle: handle,
                  surface: browser,
                  port: 5173,
                )
              : const ComputerOpen(
                  chatId: 'saved-chat',
                  surface: browser,
                  newTab: true,
                ),
        ),
        // Held rather than started: the heartbeat runs only when fired.
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, tick) {
            if (period != ComputerRpcService.heartbeat) {
              return parent.createPeriodicTimer(zone, period, tick);
            }
            final held = _HeldTimer();
            beat = () => tick(held);
            return held;
          },
        ),
      );
      check(because: 'pane $pane', view.state).equals(ComputerViewState.live);
      turn(false);
      final before = began.length;
      beat!();
      // What the tick started runs on until it would wait on the machine: a
      // request it began has passed the client's interceptor by then, as the
      // pane's renewal shows.
      await pumpEventQueue();
      final renewal = began
          .skip(before)
          .where((path) => path.contains('/browser/'));
      if (pane) {
        check(because: 'a port view needs no setting', renewal).isNotEmpty();
      } else {
        check(because: 'a chat view needs the setting', renewal).isEmpty();
      }
    }
  });

  test("a chat's Browser open whose Computer setting goes off while it is on "
      'its way asks for no view, and publishes nothing', () async {
    // While the listing, the view, or the read of the current tab (the
    // last request before the view is published) is on its way.
    for (final waiting in ['TABS', 'VIEW', 'GET']) {
      await start(version: '0.14.2', computerOn: true);
      container.read(selectedTerminalIdProvider.notifier).set('bench');
      const browser = ComputerSurfaceKind.browser;
      // A tab in the chat's browser, for the view to name as current.
      await computer.open(
        ComputerOpen(chatId: 'saved-chat', surface: browser, newTab: true),
      );
      final asked = server.browserRequests.length;
      final held = server.hold(waiting);
      final opening = computer.open(
        ComputerOpen(chatId: 'saved-chat', surface: browser),
      );
      await server.asked(waiting);
      turn(false);
      held.complete();
      await check(because: waiting, opening).throws<RpcError>();
      if (waiting == 'TABS') {
        check(
          because: waiting,
          server.browserRequests.skip(asked),
        ).not((it) => it.contains('browser/manage'));
      }
    }
  });

  test("a Tabs request whose grant ends while it is on its way asks for no "
      'view, and returns no tabs', () async {
    // (what the request is waiting for, what ends its grant)
    for (final (waiting, lost) in [
      ('TABS', 'setting'),
      ('TABS', 'pane'),
      ('VIEW', 'setting'),
      ('VIEW', 'pane'),
      ('TABS', "chat's setting"),
    ]) {
      final because = '$lost, during $waiting';
      await start(version: '0.14.2', computerOn: true);
      final byChat = lost == "chat's setting";
      container.read(selectedTerminalIdProvider.notifier).set('bench');
      final handle = await attach();
      final held = server.hold(waiting);
      final listing = byChat
          ? computer.tabs('saved-chat')
          : computer.tabs('', terminalHandle: handle);
      await server.asked(waiting);
      if (lost == 'pane') {
        await terminals.detach(handle);
      } else {
        turn(false);
      }
      held.complete();
      await check(because: because, listing).throws<RpcError>();
      if (waiting == 'TABS') {
        check(
          because: because,
          server.browserRequests,
        ).not((it) => it.contains('browser/manage'));
      }
    }
  });

  test(
    "a pane's tab the machine no longer has opens an empty browser",
    () async {
      await start(version: '0.14.2', computerOn: true);
      final handle = await attach();
      final made = await computer.open(
        ComputerOpen(
          terminalHandle: handle,
          surface: ComputerSurfaceKind.browser,
          newTab: true,
        ),
      );
      await computer.closeTab(
        ComputerTabRef(terminalHandle: handle, tabId: made.tabId!),
      );
      // Retry or Reconnect names the tab it showed last.
      final again = await computer.open(
        ComputerOpen(
          terminalHandle: handle,
          surface: ComputerSurfaceKind.browser,
          tabId: made.tabId,
        ),
      );
      check(again.state).equals(ComputerViewState.empty);
    },
  );

  test("with the Computer setting off a pane's window shows its port's tab "
      'only, and the machine is asked nothing more', () async {
    await start(version: '0.14.2');
    final handle = await attach();
    const browser = ComputerSurfaceKind.browser;
    final port = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    check(port.state).equals(ComputerViewState.live);
    final status = await computer.status('', terminalHandle: handle);
    check(status.enabled).isFalse();
    check(status.desktop).isFalse();
    check(status.browser).isTrue();
    // The port's own tab opens again by name (Reconnect).
    final again = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, tabId: 'tab-new'),
    );
    check(again.state).equals(ComputerViewState.live);

    final asked = server.browserRequests.length;
    Future<void> refused(Future<Object?> call) => check(call).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    await refused(
      computer.open(
        ComputerOpen(
          terminalHandle: handle,
          surface: ComputerSurfaceKind.desktop,
        ),
      ),
    );
    await refused(
      computer.open(
        ComputerOpen(terminalHandle: handle, surface: browser, newTab: true),
      ),
    );
    await refused(computer.tabs('', terminalHandle: handle));
    await refused(
      computer.closeTab(
        ComputerTabRef(terminalHandle: handle, tabId: 'tab-elsewhere'),
      ),
    );
    // A tab that is not a port's, named again, shows nothing.
    final other = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: browser,
        tabId: 'tab-elsewhere',
      ),
    );
    check(other.state).equals(ComputerViewState.empty);
    check(server.browserRequests.skip(asked)).isEmpty();

    // Its own tab it may close, even while the port opens it again: that
    // open then shows nothing, and the port's next open makes a new tab.
    final activating = server.hold('PATCH');
    final reopen = computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    await server.asked('PATCH');
    await computer.closeTab(
      ComputerTabRef(terminalHandle: handle, tabId: 'tab-new'),
    );
    check(server.closed).deepEquals(['tab-new']);
    activating.complete();
    check((await reopen).state).equals(ComputerViewState.empty);
    final before = server.browserRequests.length;
    final next = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    check(server.browserRequests.skip(before).first).equals('browser/sessions');
    check(next.tabId).equals('tab-new-2');
  });

  test("a port's tab closed through another pane on the machine while the "
      'port opens it again is not shown, nor remembered', () async {
    await start(version: '0.14.2', computerOn: true);
    // Two panes on one machine, in one scope: one browser.
    final handle = await attach();
    final other = await attach();
    const browser = ComputerSurfaceKind.browser;
    final first = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    check(first.tabId).equals('tab-new');
    final activating = server.hold('PATCH');
    final reopen = computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    await server.asked('PATCH');
    await computer.closeTab(
      ComputerTabRef(terminalHandle: other, tabId: 'tab-new'),
    );
    check(server.closed).deepEquals(['tab-new']);
    activating.complete();
    check((await reopen).state).equals(ComputerViewState.empty);
    final before = server.browserRequests.length;
    await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    check(server.browserRequests.skip(before).first).equals('browser/sessions');
  });

  test('a close that finishes after the account changed forgets nothing of '
      "the next account's, even a tab of the same id", () async {
    await start(version: '0.14.2', computerOn: true);
    const browser = ComputerSurfaceKind.browser;
    final before = await attach();
    await computer.open(
      ComputerOpen(terminalHandle: before, surface: browser, port: 5173),
    );
    final deleting = server.hold('DELETE');
    final closing = computer.closeTab(
      ComputerTabRef(terminalHandle: before, tabId: 'tab-new'),
    );
    await server.asked('DELETE');
    account = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    container.read(openWebUiAuthSessionEpochProvider);
    // The next account's pane, in the same browser, gets the same id.
    final handle = await attach();
    server.nextTabId = 'tab-new';
    final opened = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    check(opened.tabId).equals('tab-new');
    deleting.complete();
    await closing;
    // Its port's tab is still remembered: the next open looks it up.
    final asked = server.browserRequests.length;
    await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    check(server.browserRequests.skip(asked).first)
        .equals('browser/sessions/tab-new');
  });

  test("with the setting on a pane's window has the desktop, New Tab and the "
      'tab list; turning it off ends all but its ports\' tabs', () async {
    await start(version: '0.14.2', computerOn: true);
    final handle = await attach();
    const browser = ComputerSurfaceKind.browser;
    final status = await computer.status('', terminalHandle: handle);
    check(status.enabled).isTrue();
    check(status.desktop).isTrue();
    final desktop = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.desktop,
      ),
    );
    final made = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, newTab: true),
    );
    final port = await computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, port: 5173),
    );
    for (final view in [desktop, made, port]) {
      check(view.state).equals(ComputerViewState.live);
    }
    // The listing is asked of the machine: Open Terminal 0.19.3 and later
    // answer it in `browser/manage`'s view.
    check(
      (await computer.tabs('', terminalHandle: handle)).tabs.map((t) => t.id),
    ).contains(made.tabId!);
    check(server.browserRequests).contains('browser/tabs');
    check(server.browserRequests).contains('browser/manage');

    Future<bool> reachable(ComputerView view) => _serves(view);

    // A new tab being made as the setting goes off is not activated, and
    // is closed again.
    final making = server.hold('POST');
    final pending = computer.open(
      ComputerOpen(terminalHandle: handle, surface: browser, newTab: true),
    );
    await server.asked('POST');
    turn(false);
    final activations = server.activated.length;
    making.complete();
    await check(pending).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    check(server.activated.skip(activations)).isEmpty();
    check(server.closed).deepEquals(['tab-new-3']);

    await pumpEventQueue();
    check(await reachable(desktop)).isFalse();
    check(await reachable(made)).isFalse();
    check(await reachable(port)).isTrue();
    check((await computer.status('', terminalHandle: handle)).desktop)
        .isFalse();

    turn(true);
    check((await computer.status('', terminalHandle: handle)).desktop).isTrue();
  });

  test('a port open that names no valid port or terminal asks nothing of '
      'the machine', () async {
    // The chat's Computer is on, and its terminal is the machine: a port
    // named by the chat would otherwise open outside any handle's grant.
    await start(version: '0.14.2', computerOn: true);
    container.read(selectedTerminalIdProvider.notifier).set('bench');
    final handle = await attach();
    final detached = await attach();
    await terminals.detach(detached);
    Future<void> refused(ComputerOpen request, String code) async {
      await check(computer.open(request))
          .throws<RpcError>((e) => e.has((e) => e.code, 'code').equals(code));
    }

    const browser = ComputerSurfaceKind.browser;
    const invalid = ConduitErrorCodes.invalidParams;
    for (final port in [0, -1, 65536]) {
      await refused(
        ComputerOpen(terminalHandle: handle, surface: browser, port: port),
        invalid,
      );
    }
    await refused(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.desktop,
        port: 5173,
      ),
      invalid,
    );
    await refused(
      ComputerOpen(
        terminalHandle: handle,
        surface: browser,
        port: 5173,
        newTab: true,
      ),
      invalid,
    );
    await refused(
      ComputerOpen(
        chatId: 'chat-harbour',
        terminalHandle: handle,
        surface: browser,
      ),
      invalid,
    );
    await refused(
      const ComputerOpen(chatId: 'chat-harbour', surface: browser, port: 5173),
      invalid,
    );
    await refused(
      ComputerOpen(terminalHandle: detached, surface: browser, port: 5173),
      ConduitErrorCodes.notFound,
    );
    check(server.browserRequests).isEmpty();
  });
}

const _same = 'same';
const _none = 'none';

final class _Config extends BackendConfigNotifier {
  _Config(this._config, {required this.first});

  final BackendConfig _config;

  /// What the saved config answers until the server is read again.
  final BackendConfig? first;

  @override
  Future<BackendConfig?> build() async => first;

  @override
  Future<void> refresh({bool firstWillDo = false}) async => state = AsyncData(_config);
}

/// Open WebUI with one machine ("bench"), and a direct terminal of the
/// account's own at `/direct`.
final class _Server {
  _Server._(this._http, this.browser);

  /// The direct terminal's id: its address.
  static const String directId = '{url}/direct';

  final HttpServer _http;
  final bool browser;

  /// The bodies of the tabs made, in order.
  final List<Object?> created = <Object?>[];

  /// The ids of the tabs made, in order.
  final List<String> _made = <String>[];

  /// The id the next tab made gets, as a machine that reuses an id would.
  String? nextTabId;

  /// What an activation answers: `chrome`, or `proxy` for a tab left
  /// waiting to be taken over.
  String activationMode = 'chrome';

  /// The tabs closed, in order.
  final List<String> closed = <String>[];

  /// The chat each request to the machine's browser named
  /// (`X-Session-Id`).
  final List<String?> sessionIds = <String?>[];

  /// The paths of the requests to the machine's browser.
  final List<String> browserRequests = <String>[];

  /// The tabs activated, in order.
  final List<String> activated = <String>[];

  final Map<String, Completer<void>> _asked = <String, Completer<void>>{};
  final Map<String, Completer<void>> _holds = <String, Completer<void>>{};

  /// Holds the machine's browser's requests of [method] for a tab (a GET
  /// or PATCH of one, a POST making one) until the returned completer
  /// completes.
  Completer<void> hold(String method) {
    _asked[method] = Completer<void>();
    return _holds[method] = Completer<void>();
  }

  /// Completes once a request [hold] holds has come.
  Future<void> asked(String method) => _asked[method]!.future;

  Future<void> _held(String method) async {
    final asked = _asked[method];
    if (asked != null && !asked.isCompleted) asked.complete();
    await _holds[method]?.future;
  }

  String get url => 'http://127.0.0.1:${_http.port}';

  static Future<_Server> start({required bool browser}) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _Server._(http, browser);
    http.listen((request) => unawaited(server._handle(request)));
    return server;
  }

  Future<void> close() => _http.close(force: true);

  /// The tab a `browser/sessions/{id}` path names, while it is open.
  String? _live(String path) {
    const prefix = 'browser/sessions/';
    if (!path.startsWith(prefix)) return null;
    final id = path.substring(prefix.length);
    // Open while made more often than closed.
    final made = _made.where((tab) => tab == id).length;
    return made > closed.where((tab) => tab == id).length ? id : null;
  }

  Map<String, dynamic> _tab(String id) => <String, dynamic>{
    'id': id,
    'token': 'view-ticket',
    'chrome_available': true,
    'mode': 'chrome',
    'url': 'http://localhost:5173/',
  };

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    final text = await utf8.decoder.bind(request).join();
    const machine = '/api/v1/machines/bench/';
    Object? body;
    if (path.startsWith(machine)) {
      final rest = path.substring(machine.length);
      // A view's stream: echoed, so a viewer the relay serves gets frames.
      if ((rest.startsWith('browser/view/') || rest == 'desktop/stream') &&
          WebSocketTransformer.isUpgradeRequest(request)) {
        final stream = await WebSocketTransformer.upgrade(request);
        stream.listen(stream.add, onError: (Object _) {});
        return;
      }
      if (rest.startsWith('browser/')) {
        browserRequests.add(rest);
        sessionIds.add(request.headers.value('x-session-id'));
      }
      body = switch ((request.method, rest)) {
        ('GET', 'api/config') => <String, dynamic>{
          'features': <String, dynamic>{
            'terminal': true,
            'browser': browser,
            'desktop': true,
          },
        },
        ('GET', 'files/cwd') => <String, dynamic>{'cwd': '/home/bench'},
        ('GET', 'desktop') => <String, dynamic>{'transport': 'frames'},
        // Open Terminal 0.19.3 and later list no tabs here (a 404)...
        ('GET', 'browser/tabs') => await () async {
          await _held('TABS');
          return null;
        }(),
        // ...but in the view of `browser/manage`.
        ('POST', 'browser/manage') => await () async {
          await _held('VIEW');
          final open = [
            for (final tab in _made.toSet())
              if (_live('browser/sessions/$tab') != null) tab,
          ];
          // The current tab is the one its page is read from.
          return <String, dynamic>{
            'tabs': [
              for (final tab in open)
                <String, dynamic>{'session_id': tab, 'url': '', 'title': ''},
            ],
            if (open.isNotEmpty) 'session_id': open.last,
          };
        }(),
        ('POST', 'browser/sessions') => await () async {
          created.add(jsonDecode(text));
          final id =
              nextTabId ??
              (created.length == 1 ? 'tab-new' : 'tab-new-${created.length}');
          nextTabId = null;
          _made.add(id);
          await _held('POST');
          return <String, dynamic>{..._tab(id), 'mode': 'proxy'};
        }(),
        // A held answer is the one the machine gave when asked.
        ('GET', final at) when _live(at) != null => await () async {
          final tab = _tab(_live(at)!);
          await _held('GET');
          return tab;
        }(),
        ('PATCH', final at) when _live(at) != null => await () async {
          final id = _live(at)!;
          activated.add(id);
          await _held('PATCH');
          return <String, dynamic>{..._tab(id), 'mode': activationMode};
        }(),
        ('DELETE', final at) when _live(at) != null => await () async {
          final id = _live(at)!;
          await _held('DELETE');
          closed.add(id);
          return <String, dynamic>{};
        }(),
        _ => null,
      };
    } else {
      body = switch ((request.method, path)) {
        ('GET', '/api/v1/users/user/settings') => <String, dynamic>{
          'ui': <String, dynamic>{
            'terminalServers': [
              <String, dynamic>{'url': '$url/direct', 'name': 'Pocket'},
            ],
          },
        },
        ('GET', '/api/v1/machines/') => await () async {
          await _held('MACHINES');
          return [
            <String, dynamic>{'id': 'bench', 'name': 'Bench'},
          ];
        }(),
        ('GET', '/direct/api/config') => <String, dynamic>{
          'features': <String, dynamic>{'terminal': true},
        },
        ('GET', '/direct/files/cwd') => <String, dynamic>{'cwd': '/'},
        _ => null,
      };
    }
    if (body == null) {
      response.statusCode = HttpStatus.notFound;
    } else {
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
    }
    await response.close();
  }
}

/// Holds the next socket bound in its zone (the relay a view starts) until
/// [release], saying when it is asked for ([asked]).
final class _HeldBind extends IOOverrides {
  _HeldBind(this.asked, this.release);

  final Completer<void> asked;
  final Future<void> release;

  @override
  Future<ServerSocket> serverSocketBind(
    dynamic address,
    int port, {
    int backlog = 0,
    bool v6Only = false,
    bool shared = false,
  }) async {
    if (!asked.isCompleted) asked.complete();
    await release;
    return super.serverSocketBind(
      address,
      port,
      backlog: backlog,
      v6Only: v6Only,
      shared: shared,
    );
  }
}

/// Whether [view]'s relay still serves it: a frame a viewer sends comes back
/// from the machine (the fake machine echoes a view's stream). A viewer
/// refused, told its view ended, or closed for any other reason is not
/// served.
Future<bool> _serves(ComputerView view) async {
  final WebSocket socket;
  try {
    socket = await WebSocket.connect(
      view.streamUrl!,
      headers: <String, String>{'origin': 'http://127.0.0.1'},
    );
  } on Object {
    return false;
  }
  final frames = StreamIterator<dynamic>(socket);
  socket.add('a frame for the machine');
  final served = await frames.moveNext().catchError((Object _) => false);
  await socket.close();
  return served;
}

/// Whether a viewer that comes to [view]'s address is told the view has
/// ended ([ComputerSocketRelay.endedCloseCode]); refused is not told.
Future<bool> _told(ComputerView view) async {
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

/// A timer that never fires on its own: the test runs its callback by hand.
final class _HeldTimer implements Timer {
  var _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}
