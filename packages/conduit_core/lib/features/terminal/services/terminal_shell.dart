import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/terminal_models.dart';
import 'terminal_service.dart';

/// What a shell put out, as it came (bytes or text). With [replay], a shell
/// that was joined said it before: what it asks or copies was meant for then.
typedef TerminalShellOutput = ({Object data, bool replay});

/// The shell that was chosen can't be shown: it ended, or it refused.
final class TerminalShellGone implements Exception {
  const TerminalShellGone();
}

/// A page's shell on a terminal server: the one the page had, which goes on
/// without it on Open Terminal 0.16.2 and later, or a new one.
final class TerminalShell {
  TerminalShell._({
    required TerminalService service,
    required TerminalServerInfo server,
    required String sessionScopeId,
    required WebSocketChannel Function(Uri uri) openChannel,
    required String? Function() token,
    required void Function() requireCurrent,
    required bool chosen,
    required bool mayJoin,
  }) : _service = service,
       _server = server,
       _sessionScopeId = sessionScopeId,
       _openChannel = openChannel,
       _token = token,
       _requireCurrent = requireCurrent,
       _chosen = chosen,
       _mayJoin = mayJoin;

  /// Joins the shell that was [chosen] of those the server lists for this
  /// account, in [sessionScopeId] or another session, or fails: never another
  /// one in its place, which would get what is typed for it. With none chosen, joins [last], or
  /// else the newest, when it [mayJoin], and with none, or once it refuses,
  /// makes one. [requireCurrent] throws once the account session it is for is
  /// over: nothing is asked after that.
  static Future<TerminalShell> open({
    required TerminalService service,
    required TerminalServerInfo server,
    required String sessionScopeId,
    required bool mayJoin,
    required WebSocketChannel Function(Uri uri) openChannel,
    required String? Function() token,
    required void Function() requireCurrent,
    String? chosen,
    String? last,
  }) async {
    TerminalShell of(String scope) => TerminalShell._(
      service: service,
      server: server,
      sessionScopeId: scope,
      openChannel: openChannel,
      token: token,
      requireCurrent: requireCurrent,
      chosen: chosen != null,
      mayJoin: mayJoin,
    );
    if (chosen != null) {
      if (!mayJoin) throw const TerminalShellGone();
      requireCurrent();
      final scope = await service.scopeOfShell(
        server,
        chosen,
        sessionScopeId: sessionScopeId,
      );
      requireCurrent();
      if (scope == null) throw const TerminalShellGone();
      final shell = of(scope);
      await shell._connect(shell._named(chosen), join: true);
      return shell;
    }
    final shell = of(sessionScopeId);
    if (mayJoin) {
      requireCurrent();
      final live = await shell._live(last);
      requireCurrent();
      if (live != null) {
        try {
          await shell._connect(shell._named(live), join: true);
          return shell;
        } on Object catch (error) {
          _joinFailed(error);
        }
      }
    }
    await shell._make();
    return shell;
  }

  /// Puts the emulator back to its start, for the replay that follows: the
  /// main screen, no modes, nothing on it or above it.
  static const String resetScreen =
      '\x1b[?1049l\x1b[?1l\x1b>\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1004l'
      '\x1b[?1006l\x1b[?2004l\x1b[?25h\x1b[r\x1b[0m\x1b[H\x1b[2J\x1b[3J';

  /// The server sends a replay in pieces of this size, the last one shorter;
  /// before 0.16.5 all of it in one piece.
  static const int _replayPiece = 64 * 1024;

  /// The most of its output a server keeps, and so the longest replay.
  static const int _kept = 1024 * 1024;

  /// A replay comes at once. No server says where it ends, so after this long
  /// without a piece it has: long enough for a slow connection, as an old
  /// question answered again would be typed into the shell.
  static const Duration _replayQuiet = Duration(seconds: 10);

  final TerminalService _service;
  final TerminalServerInfo _server;
  final String _sessionScopeId;
  final WebSocketChannel Function(Uri uri) _openChannel;
  final String? Function() _token;
  final void Function() _requireCurrent;

  /// Whether it is the one somebody chose: no other takes its place.
  final bool _chosen;
  final bool _mayJoin;

  final StreamController<TerminalShellOutput> _output =
      StreamController<TerminalShellOutput>();
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  String? _resize;
  bool _joined = false;
  bool _heard = false;
  bool _replaying = false;
  bool _lastPiece = false;
  int? _replayStart;
  Timer? _quiet;
  bool _closed = false;

  /// Whether it goes on once nobody shows it: known with the first it says.
  /// Open Terminal before 0.16.2 ends it then, and has no word on its output.
  bool goesOn = false;

  /// Whether the shell that was joined is there: once it is heard of, or has
  /// had the time to say what it said before. False when it refused.
  Future<bool> get isShown => _shown.future;
  final Completer<bool> _shown = Completer<bool>();

  void _show(bool shown) {
    if (!_shown.isCompleted) _shown.complete(shown);
  }

  /// The shell this is, on the server.
  late TerminalSessionInfo session;

  /// Ends when the shell does, or its socket.
  Stream<TerminalShellOutput> get output => _output.stream;

  /// Sends keystrokes (bytes), or a `resize` or `ping` (JSON text).
  void send(Object message) {
    if (message is String && message.contains('"resize"')) _resize = message;
    _channel?.sink.add(message);
  }

  /// Lets the shell go: it goes on where the server keeps it.
  Future<void> close() async {
    _closed = true;
    _quiet?.cancel();
    _show(false);
    final channel = _channel;
    _channel = null;
    unawaited(_subscription?.cancel() ?? Future<void>.value());
    if (!_output.isClosed) unawaited(_output.close());
    await channel?.sink.close();
  }

  TerminalSessionInfo _named(String id) => TerminalSessionInfo(
    serverSelectionId: _server.selectionId,
    sessionId: id,
    sessionScopeId: _sessionScopeId,
  );

  Future<String?> _live(String? last) async {
    try {
      final ids = [
        for (final shell in await _service.liveShells(
          _server,
          sessionScopeId: _sessionScopeId,
        ))
          shell.id,
      ];
      return ids.contains(last) ? last : ids.firstOrNull;
    } on Object catch (error) {
      _joinFailed(error);
      return null;
    }
  }

  Future<void> _make() async {
    _requireCurrent();
    final made = await _service.createSession(
      _server,
      sessionScopeId: _sessionScopeId,
    );
    await _connect(made, join: false);
  }

  Future<void> _connect(TerminalSessionInfo to, {required bool join}) async {
    _requireCurrent();
    final channel = _openChannel(
      _service.buildWebSocketUri(_server, to.sessionId),
    );
    try {
      await channel.ready;
      _requireCurrent();
      final token = _token();
      if (token == null || token.isEmpty) {
        throw StateError('no credential for this terminal');
      }
      if (_closed) throw StateError('the shell was let go');
      channel.sink.add(
        jsonEncode(<String, dynamic>{
          ...buildTerminalWebSocketAuthPayload(
            _server,
            token: token,
            sessionScopeId: _sessionScopeId,
          ),
          // Asks where in the output each piece is, which tells where the
          // replay ends, and whether the server keeps its shells.
          if (join || _mayJoin) 'resume': true,
        }),
      );
    } on Object {
      // A socket that never opened may never finish closing.
      unawaited(
        channel.sink.close().then<void>((_) {}, onError: (Object _) {}),
      );
      rethrow;
    }
    session = to;
    if (!join) _show(true);
    _joined = _replaying = join;
    goesOn = false;
    _heard = _lastPiece = false;
    _replayStart = null;
    _waitForReplay();
    _channel = channel;
    if (_resize case final resize?) channel.sink.add(resize);
    _subscription = channel.stream.listen(
      _onMessage,
      onDone: _onDone,
      onError: (Object _) => _onDone(),
      cancelOnError: true,
    );
  }

  void _onMessage(dynamic message) {
    if (message is! Object) return;
    if (message is String) {
      if (_piece(message) case (:final start, :final end)?) {
        goesOn = true;
        if (!_joined) return;
        _lastPiece =
            end - start != _replayPiece ||
            end - (_replayStart ??= start) >= _kept;
        // It is on its way, however long it takes.
        _quiet?.cancel();
        if (!_heard) {
          _heard = true;
          _show(true);
          _output.add((data: utf8.encode(resetScreen), replay: true));
        }
        return;
      }
    }
    if (_joined && !_heard) {
      if (message is String && message.startsWith('{')) return;
      // Open WebUI before 0.13.1 doesn't pass `resume` on, so nothing says
      // what of this is old: this shell can't be shown.
      unawaited(_subscription?.cancel() ?? Future<void>.value());
      final channel = _channel;
      unawaited(channel?.sink.close() ?? Future<void>.value());
      return _onDone();
    }
    _output.add((data: message, replay: _replaying));
    if (_lastPiece) _replaying = false;
    _waitForReplay();
  }

  void _waitForReplay() {
    _quiet?.cancel();
    if (_replaying) {
      _quiet = Timer(_replayQuiet, () {
        _replaying = false;
        _show(true);
      });
    }
  }

  void _onDone() {
    _quiet?.cancel();
    _channel = null;
    if (_closed) return;
    // Refused: another window has it, it ended since it was listed, or it
    // doesn't say what of its output is old.
    if (_joined && !_heard) {
      _joinFailed('closed');
      if (_chosen) {
        _show(false);
        _output.addError(const TerminalShellGone());
        return unawaited(_output.close());
      }
      _joined = false;
      unawaited(_make().catchError((Object _) => close()));
      return;
    }
    unawaited(_output.close());
  }

  /// Where in the output the piece is that [message] announces; null when it
  /// announces none.
  static ({int start, int end})? _piece(String message) {
    if (!message.startsWith('{')) return null;
    try {
      final note = jsonDecode(message);
      if (note case {
        'type': 'output',
        'start': final int start,
        'end': final int end,
      }) {
        return (start: start, end: end);
      }
    } on FormatException {
      // Not one, then.
    }
    return null;
  }

  static void _joinFailed(Object error) => DebugLogger.info(
    'a live shell could not be joined',
    scope: 'terminal/shell',
    data: <String, Object?>{'errorType': error.runtimeType.toString()},
  );
}
