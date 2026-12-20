import '../models/computer_models.dart';
import '../services/computer_service.dart';

enum ComputerTabAction { select, create, close, control }

typedef ComputerTabChoice = ({ComputerTabAction action, String? id});

enum ComputerResume { hidden, discover, watch, refresh }

/// A waiting browser can discover tabs while the agent works. Changing the
/// active tab, including activating a proxy, requires an idle chat.
final class ComputerViewer {
  ComputerViewer(this.selected);

  static const heartbeat = Duration(seconds: 45);
  static const waitingRefresh = Duration(seconds: 3);
  static const connectTimeout = Duration(seconds: 20);

  ComputerSurface selected;
  ComputerConnection? connection;
  String status = 'connecting';
  bool active = true;
  bool scopeValid = true;
  bool controlling = false;
  bool stopping = false;
  bool tabsOpen = false;
  bool _activating = false;
  bool _refreshing = false;
  int generation = 0;

  bool get visible => active && scopeValid;
  bool current(int ticket) => visible && generation == ticket;
  bool get waiting => status == 'inactive' || status == 'empty';
  bool get canAttach =>
      scopeValid &&
      connection != null &&
      !connection!.requiresBrowserActivation;
  bool get shouldKeepAlive => active && canAttach;
  bool get canRefresh =>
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
    if (waiting) return ComputerResume.refresh;
    return connection == null ? ComputerResume.discover : ComputerResume.watch;
  }

  void _attach(ComputerConnection? result) {
    connection = result;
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
      final result = await service.open(ComputerSurface.browser);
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
    try {
      final result = switch (change?.action) {
        null => await service.open(selected),
        ComputerTabAction.select => await service.selectBrowserTab(change!.id!),
        ComputerTabAction.create => await service.createBrowserTab(),
        ComputerTabAction.close => await _closeTab(
          service,
          change!.id!,
          ticket,
        ),
        ComputerTabAction.control => throw StateError(
          'Control does not open a tab',
        ),
      };
      if (!current(ticket)) return false;
      // A selection that still returns a proxy must not retry activation
      // in a tight loop.
      if (change != null && result?.requiresBrowserActivation == true) {
        throw const ComputerBrowserUnavailable();
      }
      _attach(result);
    } catch (error) {
      if (!current(ticket)) return false;
      status = error is ComputerBrowserUnavailable
          ? 'browserUnavailable'
          : 'unavailable';
    } finally {
      if (generation == ticket) _activating = false;
    }
    return true;
  }

  Future<ComputerConnection?> _closeTab(
    ComputerService service,
    String id,
    int ticket,
  ) async {
    await service.closeBrowserTab(id);
    if (!current(ticket)) return null;
    final tab = preferredBrowserTab(
      await service.browserTabs(
        proceed: () {
          if (!current(ticket)) throw StateError('Computer view moved on');
        },
      ),
    );
    if (tab == null || !current(ticket)) return null;
    return service.selectBrowserTab(tab.id);
  }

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
