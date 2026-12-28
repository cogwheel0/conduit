import '../models/terminal_models.dart';
import '../services/terminal_service.dart';
import 'terminal_browser_controller.dart';
import 'terminal_change_notifier.dart';
import 'terminal_controller_gateways.dart';
import 'terminal_session_controller.dart';

enum TerminalContextFailure { load, connect }

/// Owns terminal selection, context synchronization, and reload ordering.
final class TerminalContextController with TerminalChangeNotifier {
  TerminalContextController({
    required TerminalContextGateway gateway,
    required TerminalSessionController sessionController,
    required TerminalBrowserController browserController,
    required TerminalContextValidator isCurrentContext,
    required String Function() disconnectedLabel,
    required void Function(TerminalContextFailure failure) onFailure,
  }) : _gateway = gateway,
       _sessionController = sessionController,
       _browserController = browserController,
       _isCurrentContext = isCurrentContext,
       _disconnectedLabel = disconnectedLabel,
       _onFailure = onFailure;

  final TerminalContextGateway _gateway;
  final TerminalSessionController _sessionController;
  final TerminalBrowserController _browserController;
  final TerminalContextValidator _isCurrentContext;
  final String Function() _disconnectedLabel;
  final void Function(TerminalContextFailure failure) _onFailure;

  bool _didAutoSelectFallback = false;
  bool _terminalSupported = true;

  /// Whether the server lists the account's own live shells.
  bool _mayJoinShell = false;
  bool _disposed = false;
  String? _syncKey;

  /// The last sync, where it ended before the terminal answered: the folder it
  /// was to show, null for the terminal's own, and [_leftAt].
  ({String? folder, int? leftAt})? _failed;

  /// The session as the last sync left it, for that to connect it. Another by
  /// now, it is as the user wants it; null where it was that before.
  int? _leftAt;
  int _syncGeneration = 0;

  bool get terminalSupported => _terminalSupported;

  /// Reads the lists again. [folderAsked]: the current directory was chosen
  /// for this, as where a chat has just written a file.
  Future<void> reloadBrowser({bool folderAsked = false}) async {
    if (_disposed || !_gateway.isActive) return;
    // A sync takes the shell away.
    if (_failed case final failed? when !_sessionController.hasShell) {
      return _sync(
        force: true,
        folder: folderAsked ? _gateway.currentPath : failed.folder,
        mayConnect: failed.leftAt == _sessionController.connection,
      );
    }
    await _browserController.reload();
  }

  Future<void> sync({required bool force}) => _sync(force: force);

  Future<void> _sync({
    required bool force,
    String? folder,
    bool mayConnect = true,
  }) async {
    if (_disposed) return;
    if (!_gateway.isActive) {
      await deactivate();
      return;
    }

    final service = _gateway.service;
    if (service == null) return;

    final selectedTerminalId = _gateway.selectedTerminalId;
    final selectedServer = _gateway.selectedServer;
    if (!_didAutoSelectFallback &&
        selectedTerminalId == null &&
        selectedServer != null) {
      _didAutoSelectFallback = true;
      await _gateway.selectServer(selectedServer);
      return;
    }
    if (selectedServer == null) {
      final availableServers = _gateway.availableServers;
      if (!_didAutoSelectFallback &&
          selectedTerminalId == null &&
          availableServers.isNotEmpty) {
        _didAutoSelectFallback = true;
        await _gateway.selectServer(availableServers.first);
      } else {
        _browserController.stopLiveUpdates();
        await _sessionController.disconnect(showClosedBanner: false);
        _browserController.resetLoading();
      }
      return;
    }

    final sessionScopeId = _gateway.sessionScopeId;
    final nextSyncKey =
        '${selectedServer.selectionId}::${selectedServer.modelId}::'
        '$sessionScopeId';
    if (!force && _syncKey == nextSyncKey) return;
    _syncKey = nextSyncKey;
    _mayJoinShell = false;
    _failed = null;
    final syncGeneration = ++_syncGeneration;

    _browserController.stopLiveUpdates();
    final disconnected = _sessionController.disconnect(showClosedBanner: false);
    _leftAt = mayConnect ? _sessionController.connection : null;
    await disconnected;
    if (!_isCurrentSync(syncGeneration, selectedServer, sessionScopeId)) {
      return;
    }
    _browserController.startReading();
    _sessionController.clear();
    _gateway.setConnectionState(const TerminalConnectionState.disconnected());

    try {
      final features = await service.getFeatures(
        selectedServer,
        sessionScopeId: sessionScopeId,
      );
      if (!_isCurrentSync(syncGeneration, selectedServer, sessionScopeId)) {
        return;
      }
      _setTerminalSupported(features.terminal);
      _mayJoinShell = selectedServer.listsOwnShells(features);
      _browserController.setFeatures(selectedServer, sessionScopeId, features);

      final cwd = await service.getCwd(
        selectedServer,
        sessionScopeId: sessionScopeId,
      );
      if (!_isCurrentSync(syncGeneration, selectedServer, sessionScopeId)) {
        return;
      }
      final initialPath = ensureTerminalDirectoryPath(folder ?? cwd ?? '/');
      _gateway.setCurrentPath(initialPath);

      await _browserController.loadDirectory(
        service,
        selectedServer,
        path: initialPath,
        updateServerCwd: false,
      );
      if (!_isCurrentSync(syncGeneration, selectedServer, sessionScopeId)) {
        return;
      }
      await _browserController.loadPorts(service, selectedServer);
      if (!_isCurrentSync(syncGeneration, selectedServer, sessionScopeId)) {
        return;
      }
      _browserController.startLiveUpdates(service, selectedServer);

      if (_gateway.autoConnect &&
          terminalSupported &&
          _leftAt == _sessionController.connection) {
        await _connect(service, selectedServer, sessionScopeId);
      }
    } catch (_) {
      if (_isCurrentSync(syncGeneration, selectedServer, sessionScopeId)) {
        _failed = (folder: folder, leftAt: _leftAt);
        _browserController.readingFailed(selectedServer, sessionScopeId);
        _onFailure(TerminalContextFailure.load);
      }
    }
  }

  /// Whether the server lists the page's own shells that run on it.
  bool get listsShells => _mayJoinShell;

  /// Connects to [shellId], or to none, which the answer says. Without it, to
  /// the page's last shell, its newest or a new one.
  Future<bool> connect({String? shellId}) async {
    if (_disposed || !_gateway.isActive) return false;
    final service = _gateway.service;
    final server = _gateway.selectedServer;
    if (service == null || server == null) return false;
    final shown = await _connect(
      service,
      server,
      _gateway.sessionScopeId,
      shellId: shellId,
    );
    if (_sessionController.shellId != null) _failed = null;
    return shown;
  }

  Future<void> deactivate() async {
    if (_disposed) return;
    _syncKey = null;
    _syncGeneration++;
    _browserController.stopLiveUpdates();
    await _sessionController.disconnect(showClosedBanner: false);
    _browserController.resetLoading();
  }

  Future<bool> _connect(
    TerminalService service,
    TerminalServerInfo server,
    String sessionScopeId, {
    String? shellId,
  }) => _sessionController.connect(
    service,
    server,
    sessionScopeId: sessionScopeId,
    disconnectedLabel: _disconnectedLabel(),
    onFailure: () => _onFailure(TerminalContextFailure.connect),
    mayJoin: _mayJoinShell,
    shellId: shellId,
  );

  bool _isCurrentSync(
    int syncGeneration,
    TerminalServerInfo server,
    String sessionScopeId,
  ) =>
      syncGeneration == _syncGeneration &&
      _isCurrentContext(server, sessionScopeId);

  void _setTerminalSupported(bool value) {
    if (_terminalSupported == value) return;
    _terminalSupported = value;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _syncGeneration++;
    super.dispose();
  }
}
