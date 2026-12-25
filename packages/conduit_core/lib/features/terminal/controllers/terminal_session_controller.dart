import 'dart:async';
import 'dart:convert';
import 'dart:io' show WebSocketException;
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/utf16_sanitizer.dart';

import '../models/terminal_models.dart';
import '../services/terminal_service.dart';
import '../services/terminal_shell.dart';
import 'terminal_controller_gateways.dart';
import 'terminal_screen.dart';

typedef TerminalContextValidator = bool Function(
  TerminalServerInfo server,
  String sessionScopeId,
);

/// Owns the interactive terminal session and its WebSocket lifecycle.
///
/// Selection and tab-visibility policy stay with the terminal tab; this
/// controller only connects the selected server, streams terminal I/O between
/// the socket and the [screen], and publishes the resulting connection state.
class TerminalSessionController {
  TerminalSessionController({
    required TerminalSessionGateway gateway,
    required TerminalContextValidator isCurrentContext,
    required this.screen,
  }) : _gateway = gateway,
       _isCurrentContext = isCurrentContext {
    screen
      ..onOutput = _handleTerminalOutput
      ..onResize = _sendResize;
  }

  final TerminalSessionGateway _gateway;
  final TerminalContextValidator _isCurrentContext;

  /// The emulator the session reads from and writes to.
  final TerminalScreen screen;

  TerminalShell? _shell;
  StreamSubscription<TerminalShellOutput>? _shellSubscription;

  /// The screen is given what a joined shell said before: what it answers
  /// was asked then.
  bool _replaying = false;
  Timer? _pingTimer;
  int _connectionGeneration = 0;
  String _disconnectedLabel = '';
  bool _disposed = false;

  Future<void> connect(
    TerminalService service,
    TerminalServerInfo server, {
    required String sessionScopeId,
    required String disconnectedLabel,
    required void Function() onFailure,
    bool mayJoin = false,
  }) async {
    if (_disposed ||
        _gateway.connectionState.isConnecting ||
        !_isCurrentContext(server, sessionScopeId)) {
      return;
    }

    final token = service.authTokenForServer(server);
    if (token == null || token.isEmpty) {
      _gateway.setConnectionState(const TerminalConnectionState.error());
      onFailure();
      return;
    }

    final connectionGeneration = ++_connectionGeneration;
    _gateway.setConnectionState(const TerminalConnectionState.connecting());

    try {
      final shell = await TerminalShell.open(
        service: service,
        server: server,
        sessionScopeId: sessionScopeId,
        mayJoin: mayJoin,
        openChannel: (uri) =>
            _gateway.openChannel(uri, kind: server.kind, service: service),
        token: () => token,
        requireCurrent: () {
          if (!_isCurrentConnection(
            server,
            sessionScopeId,
            connectionGeneration,
          )) {
            throw StateError('the terminal is another by now');
          }
        },
      );
      if (!_isCurrentConnection(server, sessionScopeId, connectionGeneration)) {
        await shell.close();
        return;
      }

      _disconnectedLabel = disconnectedLabel;
      _shell = shell;
      _shellSubscription = shell.output.listen(
        _handleTerminalEvent,
        onDone: () => _handleTerminalDisconnect(
          connectionGeneration: connectionGeneration,
          showClosedBanner: true,
        ),
        onError: (_) => _handleTerminalDisconnect(
          connectionGeneration: connectionGeneration,
          showClosedBanner: false,
        ),
      );

      _gateway.setActiveSession(shell.session);
      _gateway.setConnectionState(const TerminalConnectionState.connected());

      _sendResize(screen.columns, screen.rows);
      _pingTimer = Timer.periodic(
        const Duration(seconds: 25),
        (_) => _sendPingEvent(),
      );
    } catch (error) {
      if (!_isCurrentConnection(server, sessionScopeId, connectionGeneration)) {
        return;
      }
      final refused = error is WebSocketChannelException ? error.inner : error;
      DebugLogger.warning(
        'connect-failed',
        scope: 'terminal/session',
        data: {
          'errorType': refused.runtimeType.toString(),
          if (refused is WebSocketException) 'status': refused.httpStatusCode,
        },
      );
      _gateway.setActiveSession(null);
      _gateway.setConnectionState(const TerminalConnectionState.error());
      onFailure();
    }
  }

  Future<void> disconnect({
    required bool showClosedBanner,
    int? expectedConnectionGeneration,
  }) async {
    if (_disposed) {
      return;
    }
    if (expectedConnectionGeneration != null &&
        expectedConnectionGeneration != _connectionGeneration) {
      return;
    }

    final pingTimer = _pingTimer;
    final shellSubscription = _shellSubscription;
    final shell = _shell;
    final disconnectGeneration = ++_connectionGeneration;

    _pingTimer = null;
    _shellSubscription = null;
    _shell = null;

    pingTimer?.cancel();
    try {
      await shellSubscription?.cancel();
    } catch (_) {}
    try {
      await shell?.close();
    } catch (_) {}
    if (_disposed || disconnectGeneration != _connectionGeneration) {
      return;
    }

    _gateway.setActiveSession(null);
    _gateway.setConnectionState(const TerminalConnectionState.disconnected());
    if (showClosedBanner) {
      screen.write('\r\n[$_disconnectedLabel]\r\n');
    }
  }

  void clear() => screen.clear();

  void dispose() {
    _disposed = true;
    _connectionGeneration++;
    _pingTimer?.cancel();
    _pingTimer = null;
    unawaited(_shellSubscription?.cancel() ?? Future<void>.value());
    unawaited(_shell?.close() ?? Future<void>.value());
    _shellSubscription = null;
    _shell = null;
    screen
      ..onOutput = null
      ..onResize = null;
  }

  bool _isCurrentConnection(
    TerminalServerInfo server,
    String sessionScopeId,
    int connectionGeneration,
  ) {
    return connectionGeneration == _connectionGeneration &&
        _isCurrentContext(server, sessionScopeId);
  }

  void _handleTerminalEvent(TerminalShellOutput output) {
    _replaying = output.replay;
    try {
      _write(output.data);
    } finally {
      _replaying = false;
    }
  }

  void _write(Object event) {
    if (event is String) {
      screen.write(sanitizeUtf16(event));
      return;
    }
    if (event is List<int>) {
      screen.write(sanitizeUtf16(utf8.decode(event, allowMalformed: true)));
      return;
    }
    if (event is ByteBuffer) {
      screen.write(
        sanitizeUtf16(utf8.decode(event.asUint8List(), allowMalformed: true)),
      );
    }
  }

  void _handleTerminalDisconnect({
    required int connectionGeneration,
    required bool showClosedBanner,
  }) {
    if (_disposed || connectionGeneration != _connectionGeneration) {
      return;
    }
    unawaited(
      disconnect(
        showClosedBanner: showClosedBanner,
        expectedConnectionGeneration: connectionGeneration,
      ),
    );
  }

  void _handleTerminalOutput(String data) {
    if (_replaying) return;
    _shell?.send(utf8.encode(data));
  }

  void _sendResize(int columns, int rows) {
    _shell?.send(
      jsonEncode(<String, dynamic>{
        'type': 'resize',
        'cols': columns,
        'rows': rows,
      }),
    );
  }

  void _sendPingEvent() {
    _shell?.send(jsonEncode(const <String, dynamic>{'type': 'ping'}));
  }
}
