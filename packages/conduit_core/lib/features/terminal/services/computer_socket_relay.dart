import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conduit_core/utils/debug_logger.dart';

import '../models/computer_models.dart';

/// Keeps sign-in proxy cookies out of the platform WebView's cookie store,
/// and the account's token out of the viewer: a desktop socket's auth
/// message is the relay's own. Only this viewer's fixed stream endpoints are
/// reachable through the relay.
final class ComputerSocketRelay {
  ComputerSocketRelay._(this._server, this._connection, this._secret);

  /// Loopback gives the bundled document a secure context for VNC crypto.
  /// Remote HTML never loads here.
  static const viewerOrigin = 'http://127.0.0.1';
  final HttpServer _server;
  final ComputerConnection _connection;
  final String _secret;
  final _sockets = <WebSocket>{};

  /// The viewer's side of [_sockets].
  final _viewers = <WebSocket>{};
  final _clients = <HttpClient>{};

  /// How [close] ends a viewer's socket: its view has ended, and 4000 and
  /// above tell the viewer page to say so rather than reconnect
  /// (`lostDelayMs` in `tool/computer_viewer/protocol.js`).
  static const endedCloseCode = 4000;

  /// How long a relay closed with `answerLate` still answers its viewer, to
  /// tell one that comes only now (a page still loading when its view
  /// ended) that the view has ended. The viewer page retries after 1, 2, 4
  /// and 8 seconds.
  static const endedGrace = Duration(seconds: 30);
  bool _closed = false;
  int _active = 0;

  /// Binds an ephemeral IPv4 loopback port with a per-viewer secret path.
  static Future<ComputerSocketRelay> start(
    ComputerConnection connection,
  ) async {
    if (!['ws', 'wss'].contains(connection.streamUri.scheme) ||
        !connection.streamUri.path.endsWith('/stream')) {
      throw const FormatException('Invalid Computer stream');
    }
    final random = Random.secure();
    final secret = base64Url.encode(
      List.generate(32, (_) => random.nextInt(256)),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final relay = ComputerSocketRelay._(server, connection, secret);
    server.listen(relay._accept);
    return relay;
  }

  /// Local endpoint for the viewer; upstream credentials stay in Dart.
  Uri get streamUri => Uri(
    scheme: 'ws',
    host: '127.0.0.1',
    port: _server.port,
    path: '/$_secret/stream',
  );

  Future<void> _accept(HttpRequest request) async {
    final endpoint = request.uri.path.split('/').last;
    final allowed =
        endpoint == 'stream' ||
        (endpoint == 'vnc' && _connection.surface == ComputerSurface.browser) ||
        (endpoint == 'audio' &&
            _connection.surface == ComputerSurface.desktop &&
            _connection.audioAvailable);
    final refused = !_closed && _active >= 3
        ? 'limit'
        : !allowed
        ? 'endpoint'
        : request.uri.path != '/$_secret/$endpoint' || request.uri.hasQuery
        ? 'path'
        : request.headers.value('origin') != viewerOrigin
        ? 'origin'
        : !WebSocketTransformer.isUpgradeRequest(request)
        ? 'not-upgrade'
        : null;
    if (refused != null) {
      // The reason only: never the path, which holds the secret.
      DebugLogger.warning(
        'viewer-refused',
        scope: 'computer/relay',
        data: {'reason': refused},
      );
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
      return;
    }
    if (_closed) {
      // Its view has ended: told so, and nothing is asked upstream.
      final ended = await WebSocketTransformer.upgrade(request);
      await ended.close(endedCloseCode);
      return;
    }
    _active++;
    WebSocket? local;
    WebSocket? remote;
    HttpClient? client;
    StreamSubscription<dynamic>? viewer;
    try {
      final fromViewer = local = await WebSocketTransformer.upgrade(request);
      _sockets.add(fromViewer);
      _viewers.add(fromViewer);
      // Closed while it was upgraded, after [close] went through the
      // viewers: its view has ended too.
      if (_closed) {
        await fromViewer.close(endedCloseCode);
        return;
      }
      final upstreamClient = client =
          (_connection.createHttpClient?.call() ?? HttpClient())
            ..connectionTimeout = const Duration(seconds: 15);
      _clients.add(upstreamClient);
      // Listened to from the start, so a viewer gone before the upstream
      // opens is seen before the relay signs in for it, and the upstream is
      // given up at once. Everything it sends until then counts against
      // [_heldLimit] before it is read, and waits; its own auth never goes
      // on (Open WebUI would hand a later one to the machine).
      final held = <Object?>[];
      var early = 0;
      var earlyBytes = 0;
      final viewerGone = Completer<void>();
      WebSocket? upstream;
      void gone() {
        if (viewerGone.isCompleted) return;
        viewerGone.complete();
        if (upstream == null) {
          held.clear();
          upstreamClient.close(force: true);
        }
      }

      viewer = fromViewer.listen(
        (message) {
          if (_closed || viewerGone.isCompleted) return;
          final to = upstream;
          if (to == null) {
            early++;
            earlyBytes += message is String
                ? _utf8Length(message)
                : (message as List<int>).length;
            if (early > _heldLimit.messages || earlyBytes > _heldLimit.bytes) {
              unawaited(fromViewer.close(1008));
              gone();
              return;
            }
          }
          if (_isAuth(message)) return;
          if (to == null) {
            held.add(message);
            return;
          }
          try {
            to.add(message);
          } on Object {
            // The upstream closed under it: this viewer is done.
            gone();
          }
        },
        onDone: gone,
        onError: (Object _) => gone(),
        cancelOnError: true,
      );
      final uri = _connection.streamUri.replace(
        path: _connection.streamUri.path.replaceFirst(
          RegExp(r'/stream$'),
          '/$endpoint',
        ),
      );
      final cookies = _connection.proxyCookies.entries
          .map((entry) {
            final cookie = Cookie(entry.key, entry.value);
            return '${cookie.name}=${cookie.value}';
          })
          .join('; ');
      remote = await WebSocket.connect(
        uri.toString(),
        customClient: client,
        headers: {
          ..._connection.proxyHeaders,
          if (cookies.isNotEmpty) HttpHeaders.cookieHeader: cookies,
        },
        compression: CompressionOptions.compressionOff,
      ).timeout(const Duration(seconds: 20));
      _sockets.add(remote);
      DebugLogger.log(
        'upstream-open',
        scope: 'computer/relay',
        data: {'endpoint': endpoint},
      );
      if (_closed || viewerGone.isCompleted) return;
      // Open WebUI reads a desktop socket's first message as its auth.
      if (_connection.surface == ComputerSurface.desktop) remote.add(_auth());
      held.forEach(remote.add);
      held.clear();
      upstream = remote;
      final toServer = remote;
      await Future.wait([
        viewerGone.future.then(
          (_) => toServer.close(_closeCode(fromViewer.closeCode)),
        ),
        _forward(remote, local),
      ]);
    } catch (error) {
      // Never expose URLs, browser tickets, cookies or upstream error bodies.
      DebugLogger.warning(
        'upstream-failed',
        scope: 'computer/relay',
        data: {
          'endpoint': endpoint,
          'errorType': error.runtimeType.toString(),
          if (error is WebSocketException) 'status': error.httpStatusCode,
        },
      );
      final denied =
          error is WebSocketException &&
          [
            HttpStatus.unauthorized,
            HttpStatus.forbidden,
          ].contains(error.httpStatusCode);
      unawaited(local?.close(denied ? 4003 : 1011));
    } finally {
      unawaited(viewer?.cancel());
      unawaited(local?.close());
      unawaited(remote?.close());
      _sockets.remove(local);
      _viewers.remove(local);
      _sockets.remove(remote);
      client?.close(force: true);
      _clients.remove(client);
      _active--;
    }
  }

  Future<void> _forward(WebSocket source, WebSocket target) async {
    try {
      await source.forEach(target.add);
    } catch (_) {
      // Closing either side tears down its peer, including held remote input.
    } finally {
      await target.close(_closeCode(source.closeCode));
    }
  }

  /// What a viewer may send before its upstream opens. The bundled viewer
  /// sends a few small control messages then (its input waits for the
  /// stream); far more ends the viewer, never a stream cut short.
  static const _heldLimit = (messages: 256, bytes: 64 * 1024);

  /// A received text frame's payload size, counted without encoding it. It
  /// arrived as UTF-8, so its surrogates come in pairs: two each.
  static int _utf8Length(String text) {
    var bytes = 0;
    for (final unit in text.codeUnits) {
      bytes += unit < 0x80
          ? 1
          : unit < 0x800 || (unit >= 0xD800 && unit <= 0xDFFF)
          ? 2
          : 3;
    }
    return bytes;
  }

  static int _closeCode(int? code) =>
      code == 1008 || (code != null && code >= 4000) ? code! : 1000;

  /// The desktop stream's auth message, from the connection alone: the
  /// session's token as it is now ([ComputerConnection.currentToken], read as
  /// each socket signs in), the chat, and the model a terminal made per model
  /// is used for.
  String _auth() => jsonEncode({
    'type': 'auth',
    'token': _connection.currentToken ?? '',
    'chat_id': _connection.chatId,
    'model_id': ?_connection.modelId,
  });

  /// Whether Open WebUI could read [message] as an auth message: a text
  /// frame holding an object whose `type` is `auth` (binary frames never
  /// are). One with neither an escape nor a literal `"auth"` cannot be;
  /// any other is decoded, and one Dart's JSON refuses but Python's may
  /// take (`NaN`) counts as auth, as the viewer never sends one.
  static bool _isAuth(Object? message) {
    if (message is! String ||
        (!message.contains('"auth"') && !message.contains(r'\'))) {
      return false;
    }
    try {
      final decoded = jsonDecode(message);
      return decoded is Map && decoded['type'] == 'auth';
    } on FormatException {
      return true;
    }
  }

  /// Releases this viewer’s listener, sockets and pending native connections.
  ///
  /// With [answerLate], for a view ended while its viewer may not have come
  /// yet (conduitd's, which a window loads after it is published), the
  /// listener goes only after [endedGrace].
  Future<void> close({bool answerLate = false}) async {
    if (_closed) return;
    _closed = true;
    for (final socket in _sockets.toList()) {
      unawaited(
        socket.close(_viewers.contains(socket) ? endedCloseCode : null),
      );
    }
    for (final client in _clients.toList()) {
      client.close(force: true);
    }
    if (!answerLate) {
      await _server.close(force: true);
      return;
    }
    // Still answers, for [endedGrace], a viewer that comes only now; never
    // with anything of the machine's.
    Timer(endedGrace, () => unawaited(_server.close(force: true)));
  }
}
