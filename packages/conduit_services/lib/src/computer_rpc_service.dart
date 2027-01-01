import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/computer_port_access.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'terminal_model_scope.dart';
import 'terminals_service.dart';

/// A named tab a pane may no longer show: its window shows an empty browser.
final class _NotShown implements Exception {
  const _NotShown();
}

/// One open view: a relay the viewer page streams through, opened under
/// [account] (the account session it holds the credential of).
final class _View {
  _View(
    this.account,
    this.terminal,
    this.service,
    this.connection,
    this.relay, {
    this.needsSetting = false,
  });

  final Object account;

  /// The terminal handle it was opened through; empty for a chat's.
  final String terminal;
  final ComputerService service;
  final ComputerConnection connection;
  final ComputerSocketRelay relay;

  /// A chat's view, or one opened through a terminal handle for more than
  /// a port's own tab (the desktop, another tab): it needs the Computer
  /// setting, and ends when the setting is turned off.
  final bool needsSetting;
  Timer? heartbeat;

  Future<void> close() async {
    heartbeat?.cancel();
    // Its window may still be loading its page: told the view ended.
    await relay.close(answerLate: true);
  }
}

/// Implements `computer.*`: the Computer viewer of a chat's terminal, or of
/// a terminal handle's (the Mac's terminal pane, whose listening ports open
/// in its machine's own browser), over the core's [ComputerService] and
/// [ComputerSocketRelay], as mobile's viewer uses them.
///
/// The window gets a relay address and no credential: the relay writes the
/// desktop stream's auth message with the account's token itself, and adds
/// a sign-in proxy's cookies and headers itself.
///
/// A view belongs to the account session it was opened under: its relay
/// holds that account's token and its proxy's cookies. When the account
/// changes or signs out every view closes, an open the change overtakes
/// makes none, and a request for a view of another session is refused.
final class ComputerRpcService {
  /// [modelFor] is the model a turn in a chat runs with, which a terminal
  /// made per model is used for, and [fixedMachineOf] the one that a chat
  /// is held to, if any. [terminals] gives the server and scope of a
  /// terminal handle.
  ComputerRpcService(
    this._container, {
    Future<String> Function(String? chatId)? modelFor,
    Future<({String? id, bool unread, bool own})> Function(String chatId)? fixedMachineOf,
    TerminalsService? terminals,
  }) : _modelFor = modelFor,
       _fixedMachineOf = fixedMachineOf,
       _terminals = terminals {
    _accountWatch = _container.listen<Object?>(
      openWebUiAuthSessionEpochProvider,
      (previous, next) => unawaited(_closeViews()),
    );
    _settingWatch = _container.listen<bool>(computerEnabledProvider, (
      previous,
      next,
    ) {
      if (!next) unawaited(_closeNeedingSetting());
    });
  }

  final ProviderContainer _container;
  final Future<String> Function(String? chatId)? _modelFor;
  final Future<({String? id, bool unread, bool own})> Function(String chatId)?
  _fixedMachineOf;
  final TerminalsService? _terminals;
  late final ProviderSubscription<Object?> _accountWatch;
  late final ProviderSubscription<bool> _settingWatch;
  final Map<String, _View> _views = <String, _View>{};

  /// The terminals' ports: each port's tab, one open of a port at a time,
  /// and what the Computer setting allows a terminal handle (the core's,
  /// shared with the phone's Computer page).
  late final ComputerPortAccess _ports = ComputerPortAccess(
    settingOn: () => _enabled,
  );
  final Random _random = Random.secure();
  bool _disposed = false;

  /// The account session now in use.
  Object _session() => _container.read(openWebUiAuthSessionEpochProvider);

  /// Refuses work begun under [account] once another session is in use, or
  /// once the service shut down.
  void _requireSession(Object account) {
    if (_disposed) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'conduitd is stopping',
      );
    }
    if (!identical(account, _session())) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed',
      );
    }
  }

  /// The grant work begun under [account] through [terminal] (a pane's
  /// handle, or none for a chat) holds, asked before each request to the
  /// machine after the first and of what it returns or publishes: the
  /// account in use and, for a chat, the Computer setting; for a pane, its
  /// handle still attached (a pane's setting rule is its ports').
  void _requireGrant(Object account, String terminal) {
    _requireSession(account);
    if (terminal.isEmpty) {
      if (!_enabled) throw _noChat;
    } else {
      _terminals?.computerTarget(terminal);
    }
  }

  /// How often a watched browser tab is renewed, as mobile's viewer does.
  static const Duration heartbeat = Duration(seconds: 45);

  bool get _enabled => _container.read(computerEnabledProvider);

  /// With the Computer setting off, a pane's window shows its port's tab
  /// only (the maintainer's rule): no desktop, no new tab, no listing, and
  /// no closing of other tabs through its terminal handle.
  static const RpcError _portOnly = RpcError(
    code: ConduitErrorCodes.unsupported,
    debugMessage: "Computer is off: a pane shows its ports' tabs only",
  );

  static const RpcError _noChat = RpcError(
    code: ConduitErrorCodes.unsupported,
    debugMessage: 'no Computer for this chat',
  );

  /// The chat's Computer service: the setting on, a saved chat, and a
  /// terminal that it can use, its folder's or else the one selected. Null
  /// otherwise.
  Future<ComputerService?> _service(String chatId) async {
    final scope = chatId.trim();
    if (!_enabled || !isSavedTerminalChatScopeId(scope)) return null;
    final held = await _fixedMachineOf?.call(scope);
    if (held?.unread ?? false) return null;
    final fixed = held?.id;
    if (fixed == null && (held?.own ?? false)) return null;
    final selected = fixed ?? selectedTerminalIdForChat(_container.read);
    if (selected == null) return null;
    final terminal = _container.read(terminalServiceProvider);
    if (terminal == null) return null;
    final servers = (await withTerminalModel(
      await terminal.getAvailableServers(),
      _modelFor,
      scope,
    )).where((s) => s.isAvailableForChatScope(scope)).toList(growable: false);
    final server = fixed == null
        ? resolveSelectedTerminalServerForTest(servers, selected)
        : servers.where((server) => server.isNamed(fixed)).firstOrNull;
    if (server == null) return null;
    return ComputerService(terminal, server, scope);
  }

  /// The service of a terminal handle's machine, in the handle's scope. The
  /// Computer setting is about chats, so it does not apply.
  ComputerService _handleService(String handle) {
    final target =
        (_terminals ??
                (throw const RpcError(
                  code: ConduitErrorCodes.unsupported,
                  debugMessage: 'no terminals here',
                )))
            .computerTarget(handle);
    final terminal =
        _container.read(terminalServiceProvider) ??
        (throw const RpcError(
          code: ConduitErrorCodes.unauthenticated,
          debugMessage: 'terminals live on the server; sign in first',
        ));
    return ComputerService(terminal, target.server, target.scopeId);
  }

  /// A chat's service ([chatId]), or a terminal handle's, never both.
  Future<ComputerService> _require(
    String chatId, [
    String? terminalHandle,
  ]) async {
    final handle = terminalHandle?.trim() ?? '';
    if (handle.isNotEmpty) {
      if (chatId.trim().isNotEmpty) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'a chat or a terminal handle, not both',
        );
      }
      return _handleService(handle);
    }
    final service = await _guard<ComputerService?>(() => _service(chatId));
    if (service == null) throw _noChat;
    return service;
  }

  Future<ComputerStatus> status(String chatId, {String? terminalHandle}) async {
    final account = _session();
    final handle = terminalHandle?.trim() ?? '';
    final byHandle = handle.isNotEmpty;
    if (!_enabled && !byHandle) return const ComputerStatus();
    try {
      final service = byHandle
          ? await _require(chatId, terminalHandle)
          : await _service(chatId);
      // None found: the setting as it is now, which may have gone off
      // meanwhile.
      if (service == null) return ComputerStatus(enabled: _enabled);
      // The grant, asked once the terminal is found: nothing is asked of
      // the machine once a chat's Computer is off.
      if (!byHandle && !_enabled) return const ComputerStatus();
      _requireGrant(account, handle);
      final capabilities = await service.capabilities();
      if (!byHandle && !_enabled) return const ComputerStatus();
      _requireGrant(account, handle);
      return ComputerStatus(
        enabled: _enabled,
        // A pane's window offers the desktop only with the setting on.
        desktop: byHandle
            ? _ports.offersDesktop(capabilities.desktop)
            : capabilities.desktop,
        browser: capabilities.browser,
      );
    } on RpcError catch (error) {
      if (byHandle) rethrow;
      DebugLogger.warning(
        'computer status failed: ${error.code}',
        scope: 'daemon/computer',
      );
      return const ComputerStatus(enabled: true);
    } on Object catch (error) {
      // A terminal that cannot say offers nothing, as mobile's header.
      DebugLogger.warning(
        'computer status failed: ${error.runtimeType}',
        scope: 'daemon/computer',
      );
      return ComputerStatus(enabled: _enabled);
    }
  }

  /// Refuses a [ComputerOpen.port] outside 1-65535, on another surface than
  /// the browser, beside a tab to select or make, or named by a chat rather
  /// than a terminal handle: a port belongs to the terminal it was listed
  /// for, and is held to that handle's grant.
  static void _checkPort(ComputerOpen request) {
    final port = request.port;
    if (port == null) return;
    if (ComputerService.portAddress(port) == null ||
        (request.terminalHandle?.trim().isEmpty ?? true) ||
        request.surface != ComputerSurfaceKind.browser ||
        request.newTab ||
        (request.tabId?.trim().isNotEmpty ?? false)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage:
            "a terminal's port opens alone, in the browser, from 1 to 65535",
      );
    }
  }

  Future<ComputerView> open(ComputerOpen request) async {
    final account = _session();
    _requireSession(account);
    _checkPort(request);
    final terminal = request.terminalHandle?.trim() ?? '';
    final service = await _require(request.chatId, request.terminalHandle);
    // Nothing is asked of the machine once the grant has ended while its
    // terminal was found: another account in use, a chat's Computer turned
    // off, a pane's handle gone.
    _requireGrant(account, terminal);
    final surface = request.surface == ComputerSurfaceKind.desktop
        ? ComputerSurface.desktop
        : ComputerSurface.browser;
    if (terminal.isNotEmpty) {
      if (!_ports.allowsSurface(surface, newTab: request.newTab)) {
        throw _portOnly;
      }
      // Retry and Reconnect name the tab shown last: one that is not a
      // port's shows nothing, rather than failing on every retry.
      final tab = request.tabId?.trim() ?? '';
      if (tab.isNotEmpty && !_ports.showsTab(terminal, tab)) {
        return ComputerView(
          surface: request.surface,
          state: ComputerViewState.empty,
        );
      }
    }
    // A pane's window watches only the tabs it names (its port's, or one it
    // made): with none named its browser is empty, where New Tab makes one.
    // The browser's current tab would take a listing, which Open Terminal
    // 0.19 does not have.
    if (surface == ComputerSurface.browser &&
        (request.terminalHandle?.trim().isNotEmpty ?? false) &&
        request.port == null &&
        !request.newTab &&
        (request.tabId?.trim().isEmpty ?? true)) {
      return ComputerView(
        surface: request.surface,
        state: ComputerViewState.empty,
      );
    }
    // Asked when the machine is contacted, and before each later request:
    // nothing goes to it once another account is in use, the service has
    // stopped, or the pane has gone. What an open made is closed again only
    // while its account is the one in use and the service runs.
    void proceed() => _requireGrant(account, terminal);

    bool mayCleanUp() => !_disposed && identical(account, _session());
    // A port's tab, or one New Tab made: settled once its view is published
    // or not.
    ComputerPortOpen? portOpen;
    String? made;
    final ComputerConnection? connection;
    try {
      connection = await _guard<ComputerConnection?>(() async {
        final port = request.port;
        if (port != null) {
          final opened = portOpen = await _ports.open(
            service,
            terminal: terminal,
            port: port,
            proceed: proceed,
            mayCleanUp: mayCleanUp,
          );
          return opened.connection;
        }
        if (surface == ComputerSurface.browser && request.newTab) {
          final connection = await service.createBrowserTab(
            // A new tab is the setting's: not activated once it is off.
            proceed: () {
              proceed();
              if (!_enabled) throw terminal.isNotEmpty ? _portOnly : _noChat;
            },
            mayCleanUp: mayCleanUp,
          );
          made = connection.browserSession?.id;
          return connection;
        }
        final tab = request.tabId?.trim() ?? '';
        if (surface == ComputerSurface.browser && tab.isNotEmpty) {
          // Shown only while the pane may show it: not activated once the
          // setting went off while it was being read.
          return service.selectBrowserTab(
            tab,
            proceed: () {
              proceed();
              if (terminal.isNotEmpty && !_ports.showsTab(terminal, tab)) {
                throw const _NotShown();
              }
            },
          );
        }
        return service.open(surface, proceed: proceed);
      });
    } on _NotShown {
      return ComputerView(
        surface: request.surface,
        state: ComputerViewState.empty,
      );
    } on ComputerBrowserUnavailable {
      _requireSession(account);
      return ComputerView(
        surface: request.surface,
        state: ComputerViewState.browserUnavailable,
      );
    } on RpcError catch (error) {
      // A pane's window names the tab it showed last (Reconnect, Retry); once
      // the machine no longer has it, its browser is empty, where New Tab
      // makes one, rather than failing on every retry.
      if (error.code != ConduitErrorCodes.notFound ||
          (request.terminalHandle?.trim().isEmpty ?? true) ||
          (request.tabId?.trim().isEmpty ?? true)) {
        rethrow;
      }
      _requireSession(account);
      return ComputerView(
        surface: request.surface,
        state: ComputerViewState.empty,
      );
    }
    try {
      final view = await _publish(
        account,
        service,
        request,
        surface,
        terminal,
        connection,
      );
      final opened = portOpen;
      if (opened != null && opened.closed) {
        // Its tab was closed through the pane while the view started.
        await opened.abandon(mayCleanUp: () => false);
        final handle = view.handle;
        if (handle != null) await close(handle);
        return ComputerView(
          surface: request.surface,
          state: ComputerViewState.empty,
        );
      }
      opened?.commit();
      return view;
    } catch (_) {
      // No view owns what this open made: it goes too.
      final opened = portOpen;
      if (opened != null) {
        await opened.abandon(mayCleanUp: mayCleanUp);
      } else {
        await ComputerPortAccess.undo(service, made, mayCleanUp: mayCleanUp);
      }
      rethrow;
    }
  }

  /// The view of [connection], published: its relay started and its owner
  /// still there, or a throw with nothing kept.
  Future<ComputerView> _publish(
    Object account,
    ComputerService service,
    ComputerOpen request,
    ComputerSurface surface,
    String terminal,
    ComputerConnection? connection,
  ) async {
    _requireGrant(account, terminal);
    if (connection == null) {
      return ComputerView(
        surface: request.surface,
        state: ComputerViewState.empty,
      );
    }
    final session = connection.browserSession;
    // A port's own view never needs the setting. Its tab is committed only
    // once the view is published, so the request says it is a port's.
    bool needsSetting() =>
        terminal.isNotEmpty &&
        _ports.needsSetting(terminal, surface, session?.id) &&
        !(request.port != null && session != null);
    if (connection.requiresBrowserActivation) {
      // Nothing of a tab the pane may no longer show.
      if (needsSetting() && !_enabled) {
        return ComputerView(
          surface: request.surface,
          state: ComputerViewState.empty,
        );
      }
      return ComputerView(
        surface: request.surface,
        state: ComputerViewState.inactive,
        tabId: session?.id,
        title: session?.title ?? '',
        url: session?.url ?? '',
      );
    }
    final live = connection;
    final relay = await ComputerSocketRelay.start(live);
    // Worked out again once the relay is up: the setting may have been
    // turned off, or a port's tab closed (and so no longer the pane's),
    // while it started.
    final needsSettingNow = needsSetting();
    try {
      _requireGrant(account, terminal);
      if (needsSettingNow && !_enabled) throw _portOnly;
    } on RpcError {
      await relay.close();
      rethrow;
    }
    final handle = _newKey();
    final view = _View(
      account,
      terminal,
      service,
      live,
      relay,
      // A chat's view is the Computer setting's (the maintainer's,
      // 2026-12-20): it ends when the setting is turned off, as on phones.
      needsSetting: terminal.isEmpty || needsSettingNow,
    );
    // A view opened through a terminal handle belongs to it: it ends when the
    // handle goes, and is not published once the handle has gone.
    if (terminal.isNotEmpty &&
        !(_terminals?.whileAttached(terminal, () => close(handle)) ?? false)) {
      await relay.close();
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no such terminal handle',
      );
    }
    // Asked before each renewal and its second request: the grant (a chat's
    // Computer setting, a pane's handle; a port's view needs no setting) and
    // this view still open.
    void renewing() {
      _requireGrant(account, terminal);
      if (!identical(_views[handle], view)) {
        throw StateError('Computer view closed');
      }
    }

    view.heartbeat = Timer.periodic(heartbeat, (_) {
      try {
        renewing();
      } on Object {
        return;
      }
      unawaited(
        // A pane's view renews the tab it named, which needs no listing.
        service
            .keepAlive(live, byId: terminal.isNotEmpty, proceed: renewing)
            .catchError((Object _) {
              // The stream reports connectivity.
            }),
      );
    });
    _views[handle] = view;
    return ComputerView(
      surface: request.surface,
      handle: handle,
      streamUrl: relay.streamUri.toString(),
      transport: connection.transport,
      audio: connection.audioAvailable,
      tabId: session?.id,
      title: session?.title ?? '',
      url: session?.url ?? '',
    );
  }

  Future<ComputerTabs> tabs(String chatId, {String? terminalHandle}) async {
    final account = _session();
    final handle = terminalHandle?.trim() ?? '';
    final service = await _require(chatId, terminalHandle);
    // The grant, and a pane's listing needs the setting: asked first,
    // before a second request (Open Terminal 0.19.3's view) and of the
    // answer.
    void mayList() {
      _requireGrant(account, handle);
      if (handle.isNotEmpty && !_ports.allowsListing) throw _portOnly;
    }

    mayList();
    final tabs = await _guard(() => service.browserTabs(proceed: mayList));
    mayList();
    return ComputerTabs(
      tabs: <ComputerTab>[
        for (final tab in tabs)
          ComputerTab(
            id: tab.id,
            title: tab.title,
            url: tab.url,
            selected: tab.selected,
          ),
      ],
    );
  }

  Future<void> closeTab(ComputerTabRef request) async {
    final account = _session();
    final service = await _require(request.chatId, request.terminalHandle);
    final terminal = request.terminalHandle?.trim() ?? '';
    if (terminal.isNotEmpty && !_ports.allowsClose(terminal, request.tabId)) {
      throw _portOnly;
    }
    // The grant, asked once the terminal is found.
    _requireGrant(account, terminal);
    // Gone from the browser for every terminal in it, a chat's included;
    // unless the account changed meanwhile.
    final closed = _ports.closing(service, request.tabId);
    await _guard(() => service.closeBrowserTab(request.tabId));
    closed();
  }

  Future<void> shortcut(ComputerShortcut request) async {
    final view =
        _views[request.handle] ??
        (throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such Computer view',
        ));
    // A view of another session is closing, or closed (its credential is
    // that account's), and a chat's view sends nothing once its Computer is
    // off.
    _requireGrant(view.account, view.terminal);
    try {
      await _guard(
        () => view.service.sendShortcut(view.connection, request.key),
      );
    } on FormatException {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'not a key combination',
      );
    }
  }

  Future<void> close(String handle) async {
    await _views.remove(handle)?.close();
  }

  Future<void> dispose() async {
    _disposed = true;
    _accountWatch.close();
    _settingWatch.close();
    await _closeViews();
  }

  /// The setting was turned off: chats' views, and a pane's views of more
  /// than its ports' tabs, end.
  Future<void> _closeNeedingSetting() async {
    final ending = [
      for (final entry in _views.entries)
        if (entry.value.needsSetting) entry.key,
    ];
    for (final handle in ending) {
      await close(handle);
    }
  }

  Future<void> _closeViews() async {
    final views = _views.values.toList();
    _views.clear();
    _ports.clear();
    for (final view in views) {
      await view.close();
    }
  }

  String _newKey() {
    final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// The terminal's failures as the protocol's errors.
  static Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on RpcError {
      rethrow;
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      throw RpcError(
        code: switch (status) {
          401 || 403 => ConduitErrorCodes.unauthorized,
          404 => ConduitErrorCodes.notFound,
          400 || 409 || 422 => ConduitErrorCodes.conflict,
          null => ConduitErrorCodes.connectionFailed,
          _ => ConduitErrorCodes.serverError,
        },
        args: <String, String>{'status': '${status ?? ''}'},
        debugMessage: 'Computer request failed ($status)',
        retryable: status == null || status >= 500,
      );
    }
  }
}
