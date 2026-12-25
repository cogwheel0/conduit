import 'dart:async';

import 'package:dio/dio.dart';

import '../models/computer_models.dart';
import '../services/computer_port_access.dart';
import '../services/computer_service.dart';

enum ComputerTabAction { select, create, close, control }

typedef ComputerTabChoice = ({ComputerTabAction action, String? id});

enum ComputerResume { hidden, discover, watch, refresh }

/// A terminal's listening port, shown in a Computer page of its own: the
/// tab of the machine's browser at it, found again or made
/// ([ComputerPortAccess.open]). Its page lists no tabs (Open Terminal 0.19
/// has no listing), and nothing is asked of the machine for it once [live]
/// says the page no longer shows what the port was listed for.
final class ComputerViewerPort {
  const ComputerViewerPort({
    required this.access,
    required this.terminal,
    required this.number,
    required this.live,
    required this.sameAccount,
  });

  final ComputerPortAccess access;

  /// The terminal, as [access] names it.
  final String terminal;

  final int number;

  /// Whether the page still belongs to what the port was listed for
  /// (`computerViewerPort` in the core's Computer providers): asked, as the
  /// viewer's scope, before anything more goes to the machine.
  final bool Function() live;

  /// Whether a tab an open made may still be closed: the same account.
  final bool Function() sameAccount;
}

/// A waiting browser can discover tabs while the agent works. Changing the
/// active tab, including activating a proxy, requires an idle chat.
///
/// With a [port], the viewer shows that port's tab: it never lists tabs or
/// refreshes a waiting browser, renews its tab by id, and follows the
/// Computer setting's rule for a terminal's ports
/// ([ComputerPortAccess.allowsSurface]).
final class ComputerViewer {
  ComputerViewer(this.selected, {this.port});

  final ComputerViewerPort? port;

  static const heartbeat = Duration(seconds: 45);
  static const waitingRefresh = Duration(seconds: 3);
  static const connectTimeout = Duration(seconds: 20);

  ComputerSurface selected;
  ComputerConnection? connection;
  String status = 'connecting';

  bool _hasBrowser = true;

  /// Whether another try can help once the view failed: not where the machine
  /// has no browser to show.
  bool get mayRetry => status != 'browserUnavailable' || _hasBrowser;
  bool active = true;
  bool scopeValid = true;
  bool controlling = false;
  bool stopping = false;
  bool tabsOpen = false;
  bool _activating = false;
  bool _refreshing = false;

  /// The tab New Tab made that the page shows, which Retry shows again;
  /// kept while a later open fails or the Desktop is shown, and dropped
  /// once the browser shows another or none.
  String? _madeTab;
  int generation = 0;

  /// What the view shows is still wanted: a chat's scope, or what a port
  /// was listed for. Every later step asks it: an open, its requests and
  /// what it attaches, a tab change, the heartbeat.
  bool get _inScope => scopeValid && (port?.live() ?? true);
  bool get visible => active && _inScope;
  bool current(int ticket) => visible && generation == ticket;
  bool get waiting => status == 'inactive' || status == 'empty';
  bool get canAttach =>
      _inScope && connection != null && !connection!.requiresBrowserActivation;
  bool get shouldKeepAlive => active && canAttach;

  /// A port's tab is renewed by its id, which needs no listing.
  bool get renewsById => port != null;

  /// A port's page shows more than its port's tab (the desktop, another
  /// tab, or no tab), which needs the Computer setting: with the setting
  /// off it goes back to the port's tab.
  bool get needsSetting {
    final port = this.port;
    return port != null &&
        port.access.needsSetting(
          port.terminal,
          selected,
          connection?.browserSession?.id,
        );
  }

  bool get canRefresh =>
      port == null &&
      visible &&
      waiting &&
      !tabsOpen &&
      !stopping &&
      !_activating &&
      !_refreshing &&
      selected == ComputerSurface.browser;

  String? activationId({required bool agentWorking}) =>
      visible &&
          status == 'inactive' &&
          !_activating &&
          !tabsOpen &&
          !stopping &&
          !agentWorking &&
          selected == ComputerSurface.browser
      ? connection?.browserSession?.id
      : null;

  bool canControl({required bool agentWorking}) => canControlComputer(
    active: active,
    scopeValid: scopeValid,
    stopping: stopping,
    agentWorking: agentWorking,
    status: status,
  );

  void invalidate() {
    generation++;
    scopeValid = false;
    _activating = controlling = false;
    connection = null;
  }

  /// A pending tab change must be rediscovered in Watch, even if the
  /// response ends before the old request returns.
  bool agentStarted() {
    final rediscover = _activating;
    _activating = false;
    if (controlling || tabsOpen || rediscover) generation++;
    return rediscover && visible;
  }

  ComputerResume visibility(bool resumed) {
    active = resumed;
    generation++;
    _activating = controlling = stopping = false;
    if (!waiting) status = 'connecting';
    if (!visible) return ComputerResume.hidden;
    // A port's page refreshes nothing: an empty browser the setting no
    // longer allows opens the port's tab again.
    final port = this.port;
    if (waiting && port != null && needsSetting && !port.access.settingOn) {
      return ComputerResume.discover;
    }
    if (waiting) return ComputerResume.refresh;
    return connection == null ? ComputerResume.discover : ComputerResume.watch;
  }

  void _attach(ComputerConnection? result) {
    connection = result;
    // The Desktop shown meanwhile leaves the browser's tab as it was.
    if (result?.surface != ComputerSurface.desktop &&
        result?.browserSession?.id != _madeTab) {
      _madeTab = null;
    }
    status = switch (result) {
      null => 'empty',
      ComputerConnection(requiresBrowserActivation: true) => 'inactive',
      _ => 'connecting',
    };
  }

  Future<bool> refresh(ComputerService service) async {
    if (!canRefresh) return false;
    _refreshing = true;
    final ticket = generation;
    try {
      final result = await service.open(
        ComputerSurface.browser,
        proceed: _proceed(ticket),
      );
      if (!current(ticket) || tabsOpen || !waiting) return false;
      _attach(result);
      return true;
    } catch (_) {
      // The agent can be between closing and creating tabs.
      return false;
    } finally {
      _refreshing = false;
    }
  }

  bool acceptsChoice(ComputerTabChoice choice) {
    if (!visible || selected != ComputerSurface.browser) return false;
    if (choice.action == ComputerTabAction.control) return true;
    if (!controlling) return false;
    return switch (choice.action) {
      ComputerTabAction.select =>
        choice.id != null &&
            (choice.id != connection?.browserSession?.id ||
                connection?.requiresBrowserActivation == true),
      ComputerTabAction.close => choice.id != null,
      ComputerTabAction.create => true,
      ComputerTabAction.control => false,
    };
  }

  Future<bool> open(
    ComputerService service, {
    ComputerTabChoice? change,
  }) async {
    if (!visible) return false;
    final ticket = ++generation;
    _activating = change != null;
    status = 'connecting';
    connection = null;
    controlling = stopping = false;
    final port = this.port;
    final proceed = _proceed(ticket);
    try {
      if (port != null && change == null) {
        if (selected == ComputerSurface.browser) {
          // Retry and Reconnect show the tab shown last, as the Mac's window
          // names it: one New Tab made, while the setting shows it; else
          // the port's, even one found gone or off its port.
          final made = _madeTab;
          return made != null && port.access.showsTab(port.terminal, made)
              ? await _reopen(service, made, ticket)
              : await _openPort(service, port, ticket);
        }
        if (!port.access.allowsSurface(selected, newTab: false)) {
          throw StateError('Computer is off: a port shows its tab only');
        }
      }
      final result = switch (change?.action) {
        null => await service.open(selected, proceed: proceed),
        ComputerTabAction.select when port != null => throw StateError(
          "A port's page lists no tabs",
        ),
        ComputerTabAction.select => await service.selectBrowserTab(
          change!.id!,
          proceed: proceed,
        ),
        ComputerTabAction.create => await _createTab(service, proceed),
        ComputerTabAction.close => await _closeTab(
          service,
          change!.id!,
          ticket,
        ),
        ComputerTabAction.control => throw StateError(
          'Control does not open a tab',
        ),
      };
      if (!current(ticket)) {
        // A port's page lists no tabs, so it never finds a new tab it
        // no longer shows again: it is closed while the account is the same.
        if (port != null && change?.action == ComputerTabAction.create) {
          unawaited(
            ComputerPortAccess.undo(
              service,
              result?.browserSession?.id,
              mayCleanUp: port.sameAccount,
            ),
          );
        }
        return false;
      }
      // A selection that still returns a proxy must not retry activation
      // in a tight loop.
      if (change != null && result?.requiresBrowserActivation == true) {
        throw const ComputerBrowserUnavailable();
      }
      _attach(result);
      if (change?.action == ComputerTabAction.create) {
        _madeTab = result?.browserSession?.id;
      }
    } catch (error) {
      if (!current(ticket)) return false;
      status = error is ComputerBrowserUnavailable
          ? 'browserUnavailable'
          : 'unavailable';
      _hasBrowser = error is! ComputerBrowserUnavailable || error.installed;
    } finally {
      if (generation == ticket) _activating = false;
    }
    return true;
  }

  /// The port's tab, committed as the port's once this view still wants
  /// it; a tab made for a view that has moved on is closed again while the
  /// account is the same. One closed while it was opened (a Close Tab
  /// finishing late) leaves an empty browser.
  Future<bool> _openPort(
    ComputerService service,
    ComputerViewerPort port,
    int ticket,
  ) async {
    final opened = await port.access.open(
      service,
      terminal: port.terminal,
      port: port.number,
      proceed: _proceed(ticket),
      mayCleanUp: port.sameAccount,
    );
    if (!current(ticket)) {
      unawaited(opened.abandon(mayCleanUp: port.sameAccount));
      return false;
    }
    if (opened.closed) {
      await opened.abandon(mayCleanUp: () => false);
      if (!current(ticket)) return false;
      _attach(null);
      return true;
    }
    opened.commit();
    _attach(opened.connection);
    return true;
  }

  /// [id], a tab New Tab made, shown again; one the machine no longer has
  /// leaves an empty browser, where New Tab makes another.
  Future<bool> _reopen(ComputerService service, String id, int ticket) async {
    ComputerConnection? reopened;
    try {
      reopened = await service.selectBrowserTab(id, proceed: _proceed(ticket));
    } on DioException catch (error) {
      if (error.response?.statusCode != 404) rethrow;
    }
    if (!current(ticket)) return false;
    // A port's page cannot take over a tab Chrome does not run.
    if (reopened?.requiresBrowserActivation == true) {
      throw const ComputerBrowserUnavailable();
    }
    _attach(reopened);
    return true;
  }

  Future<ComputerConnection> _createTab(
    ComputerService service,
    void Function() proceed,
  ) {
    final port = this.port;
    if (port != null &&
        !port.access.allowsSurface(ComputerSurface.browser, newTab: true)) {
      throw StateError('Computer is off: a port shows its tab only');
    }
    // A tab made for a view that has moved on is closed again, but never
    // once its account, or for a chat its scope, is gone.
    return service.createBrowserTab(
      proceed: proceed,
      mayCleanUp: port?.sameAccount ?? () => scopeValid,
    );
  }

  Future<ComputerConnection?> _closeTab(
    ComputerService service,
    String id,
    int ticket,
  ) async {
    final port = this.port;
    if (port != null) {
      if (!port.access.allowsClose(port.terminal, id)) {
        throw StateError('Computer is off: a port closes its tab only');
      }
      // Its browser is empty then: a port's page lists no other tab.
      final closed = port.access.closing(service, id);
      await service.closeBrowserTab(id);
      closed();
      return null;
    }
    await service.closeBrowserTab(id);
    if (!current(ticket)) return null;
    final tab = preferredBrowserTab(
      await service.browserTabs(proceed: _proceed(ticket)),
    );
    if (tab == null || !current(ticket)) return null;
    return service.selectBrowserTab(tab.id, proceed: _proceed(ticket));
  }

  /// Nothing more goes to the machine for an open this viewer has moved on
  /// from (a newer open, the app in the background, its scope or its port's
  /// target gone).
  void Function() _proceed(int ticket) => () {
    if (!current(ticket)) {
      throw StateError('Computer view moved on');
    }
  };

  void streamStatus(String value) {
    status = value;
    if (value == 'live') return;
    controlling = stopping = false;
    generation++;
  }
}

/// A competing viewer, expired session or policy refusal needs an explicit
/// reopen. Transient failures back off until a live frame resets the count.
Duration? computerRetryDelay(int closeCode, int attempt) {
  if (closeCode >= 4000 || closeCode == 1008) return null;
  return Duration(seconds: const [1, 2, 4, 8, 10][attempt.clamp(0, 4)]);
}

typedef ComputerViewport = ({int width, int height, bool mobile});

ComputerViewport computerViewport({
  required double width,
  required double height,
  bool desktopSite = false,
}) => (
  width: width.round().clamp(desktopSite ? 1024 : 320, 1280),
  height: height.round().clamp(desktopSite ? 768 : 240, 1080),
  mobile: !desktopSite && width < 600,
);

extension ComputerViewportConfig on ComputerViewport {
  Map<String, Object> toJson() => {
    'width': width,
    'height': height,
    'mobile': mobile,
  };
}

/// Keyboard insets only scale the current frame. A new viewer still needs an
/// initial viewport even when a keyboard is already up.
ComputerViewport? nextComputerViewport({
  required ComputerViewport? sent,
  required bool held,
  required double width,
  required double height,
}) {
  if (held && sent != null) return null;
  final next = computerViewport(width: width, height: height);
  return next == sent ? null : next;
}
