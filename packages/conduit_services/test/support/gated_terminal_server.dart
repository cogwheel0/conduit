import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Open WebUI behind a sign-in proxy: every request, sockets included, must
/// carry the proxy's header and cookie, or the proxy answers 401.
final class GatedTerminalServer {
  GatedTerminalServer._(this._server, this.gate, this._cookie);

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

  /// The account's shells of other sessions, by session. A server before
  /// 0.18.7 doesn't list them, nor what runs in any.
  Map<String, String> elsewhere = <String, String>{};
  bool sessions = true;

  /// The chats asked for by id, and those that are gone.
  final List<String> chatsAsked = <String>[];
  Set<String> goneChats = <String>{};

  /// The sessions a list of shells was asked for, and the shells joined,
  /// with whether as one that went on.
  final List<String?> listed = <String?>[];
  final List<(String, bool)> joined = <(String, bool)>[];
  final List<Object?> joinedAs = <Object?>[];
  final List<String> ended = <String>[];

  /// Holds the answers to it until completed.
  Completer<void>? folderHold;

  /// What the terminal's folder is set to, as it is asked.
  Stream<Object?> get folders => _folders.stream;
  final StreamController<Object?> _folders = StreamController<Object?>.broadcast();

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

  /// How many more reads of the terminals fail.
  int listFailures = 0;

  /// The model each call to the per-model terminal named
  /// (`X-Machine-Model-Id`, as Open WebUI 0.14.1 reads it), in order.
  final List<String?> modelIds = <String?>[];

  /// The chat scope each of those calls named (`X-Session-Id`), in order.
  final List<String?> sessionIds = <String?>[];

  /// What every file of "box" holds.
  String content = 'High water';

  /// The requests made to the terminal "box".
  int boxAsked = 0;

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<GatedTerminalServer> start({
    String gate = 'open',
    String cookie = 'pass',
  }) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = GatedTerminalServer._(http, gate, cookie);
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
        joinedAs.add(frame['chat_id']);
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
    const ends = '/api/v1/terminals/box/sessions/shell/';
    if (request.method == 'DELETE' && path.startsWith(ends)) {
      ended.add('elsewhere: ${Uri.decodeComponent(path.substring(ends.length))}');
      response.write('{}');
      await response.close();
      return;
    }
    if (path.startsWith('/api/v1/chats/')) {
      final id = path.substring('/api/v1/chats/'.length);
      chatsAsked.add(id);
      if (goneChats.contains(id)) {
        // As Open WebUI 0.14.3 says it.
        response
          ..statusCode = HttpStatus.unauthorized
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'detail': "We could not find what you're looking for :/",
            }),
          );
      } else {
        response.statusCode = HttpStatus.serviceUnavailable;
      }
      await response.close();
      return;
    }
    if (request.method == 'DELETE' && path.startsWith('$shells/')) {
      ended.add(path.substring(shells.length + 1));
      live.remove(ended.last);
      response.write('{}');
      await response.close();
      return;
    }
    if (request.method == 'GET' &&
        sessions &&
        path == '/api/v1/terminals/box/sessions') {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(<Map<String, Object?>>[
          {'kind': 'command', 'id': 's-1', 'command': 'not a shell'},
          {'kind': 'shell', 'id': 's-2', 'command': 'vim'},
          for (final MapEntry(key: chat, value: id) in elsewhere.entries)
            {'kind': 'shell', 'id': id, 'chat_id': chat, 'command': 'top'},
        ]),
      );
      await response.close();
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
    if (request.method == 'POST' && path == '${files}cwd') {
      _folders.add(jsonDecode(await utf8.decoder.bind(request).join()));
      await folderHold?.future;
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
      case ('GET', '/api/v1/terminals/') when listFailures > 0:
        listFailures--;
        response.statusCode = HttpStatus.internalServerError;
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
        body = <String, dynamic>{'content': content};
      case (
        'POST' || 'DELETE',
        '/api/v1/terminals/box/files/cwd' ||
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
