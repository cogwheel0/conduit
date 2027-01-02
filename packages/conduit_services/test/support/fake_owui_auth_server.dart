import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:conduit_core/testing/fake_open_webui_server.dart';

import 'fake_owui_envelope_routes.dart';
import 'fake_owui_note_routes.dart';

part 'fake_owui_answers.dart';
part 'fake_owui_chats.dart';
part 'fake_owui_held_answers.dart';
part 'fake_owui_sessions.dart';

/// Just enough of an Open WebUI server on a loopback port to sign in to:
/// health, config, password sign-in (with a second step for the users in
/// `twoStep`, whose `mfa/verify` takes any code), the current user and
/// sign-out, for a fixed set of synthetic users. Every other authenticated read answers an
/// empty list (or, for the model list, an empty `data`), so the core's
/// background loads find an empty account rather than an error.
///
/// With [models] set it also takes the core's Open WebUI sends, as
/// [FakeOwuiChats] describes: a socket, chats made and saved, and
/// each answer run as a task whose words arrive on the socket, with a hold
/// at admission and one on the stream.
final class FakeOwuiAuthServer {
  FakeOwuiAuthServer._(
    this._server,
    this._users,
    this._twoStep,
    this.proxyCookie,
  );

  final HttpServer _server;
  final Map<String, ({String id, String name, String password})> _users;
  final Set<String> _twoStep;
  _Sessions _sessions = _Sessions();
  Map<String, String> get _tokens => _sessions.tokens;
  final Map<String, String> _challenges = <String, String>{};

  final sessionRoutes = FakeOwuiSessionRoutes();

  /// What this listener has issued (sessions and challenges).
  var _issued = 0;

  /// A new token or challenge named with [prefix]: unique across every
  /// listener sharing these sessions, so no sign-in takes another's.
  String _issue(String prefix) {
    _issued++;
    return '$prefix-${++_sessions.issued}';
  }

  /// While set, the next current-user read (how a client checks a session
  /// it was just given) waits for it, once; [sessionChecked] completes when
  /// it arrives.
  Completer<void>? holdSessionCheck;

  /// While set, a read of the user's settings
  /// (`GET /api/v1/users/user/settings`) waits for it, but for those
  /// [settingsPass] lets through; [settingsAsked] completes as one reaches it.
  Completer<void>? holdSettings;
  bool Function()? settingsPass;

  /// Whether that read is refused with a 500 now, as [settingsBroken] refuses
  /// every one.
  bool Function()? settingsRefused;

  /// Whether that read is refused with a 500.
  bool settingsBroken = false;
  bool directConnections = false;

  /// [email] keeps a Direct connection in the account, with [model].
  void keepDirectConnection(String email, {required String model}) {
    directConnections = true;
    _settings[email] = {
      'ui': {
        'directConnections': {
          'OPENAI_API_BASE_URLS': ['https://kept.example.test/v1'],
          'OPENAI_API_KEYS': ['key'],
          'OPENAI_API_CONFIGS': {
            '0': {
              'enable': true,
              'model_ids': [model],
            },
          },
        },
      },
    };
  }
  final _settings = <String, Map<String, dynamic>>{};
  Completer<void> settingsAsked = Completer<void>();
  Completer<void> sessionChecked = Completer<void>();

  /// While set, a read of the model list waits for it; [modelsAsked]
  /// completes as one reaches it.
  Completer<void>? holdModels;

  /// Whether a read that begins now is refused with a 500.
  bool modelsBroken = false;
  Completer<void> modelsAsked = Completer<void>();

  /// What `/api/config` names in its `features` to an account alone.
  Map<String, Object?> accountFeatures = const <String, Object?>{};

  /// While set, a read of `/api/config` waits for it.
  Completer<void>? holdConfig;

  /// Whether that read is refused with a 500.
  bool configBroken = false;

  /// While set, a read of the account's machines waits for it.
  Completer<void>? holdMachines;

  /// While set, a read of the user's permissions waits for it;
  /// [permissionsAsked] completes as one reaches it.
  Completer<void>? holdPermissions;
  Completer<void> permissionsAsked = Completer<void>();

  /// While set, a sign-in proxy in front turns every request away with its
  /// own sign-in page (HTML), as an expired proxy session does -- but one
  /// carrying the renewed proxy cookie [proxyAccepts], when that is set.
  bool proxyRefuses = false;
  String? proxyAccepts;

  /// The session the last password sign-in was given.
  String? lastIssued;

  /// The token the next password sign-in is given, once: an older server can
  /// give the same one again.
  String? nextToken;

  /// The email of every user whose session was ended through sign-out.
  final List<String> signedOut = <String>[];
  final _signOuts = StreamController<void>.broadcast(sync: true);

  /// Once [email] is in [signedOut] past the first [after]: a sign-out asks
  /// the server when it is done here, and waits for no answer.
  Future<void> signsOut(String email, {int after = 0}) async {
    while (!signedOut.skip(after).contains(email)) {
      await _signOuts.stream.first;
    }
  }

  /// Passwords changed through `update/password`, by email.
  final Map<String, String> _changedPasswords = <String, String>{};

  /// [email] signs in with [password] from here on, as changed elsewhere.
  void changePassword(String email, String password) =>
      _changedPasswords[email] = password;

  /// Each user's own notes, by email, as Open WebUI's notes routes keep
  /// them.
  final Map<String, FakeOpenWebUiServer> _notes =
      <String, FakeOpenWebUiServer>{};

  /// The notes the server keeps for [email]: only that user's own.
  FakeOpenWebUiServer notesOf(String email) =>
      _notes.putIfAbsent(email, FakeOpenWebUiServer.new);

  /// The method and path of every request, in order.
  final List<String> requests = <String>[];

  /// Told of each request, as [requests] keeps it, before it is answered.
  void Function(String request)? onRequest;

  /// Sends every POST on to its https address, as a proxy in front does.
  bool httpsOnly = false;

  /// The models the server offers (`/api/models`).
  List<String> models = const <String>[];

  /// Those of them the admin set as the default.
  List<String> defaultModels = const <String>[];

  /// The name a model of [models] goes by, by id; its id when none.
  Map<String, String> modelNames = const <String, String>{};

  List<Map<String, dynamic>> tools = const [];

  /// The toggle filters of a model of [models], by id.
  final modelFilters = <String, List<String>>{};

  /// What the admin set for a model of [models], by id.
  final modelCapabilities = <String, Map<String, bool>>{};
  final modelRecords = <String, Map<String, dynamic>>{};

  /// What `/api/v1/users/permissions` answers for every user: none set
  /// (each allowed, as Open WebUI's defaults are) unless a test sets one.
  Map<String, dynamic> permissions = <String, dynamic>{};

  /// What every user is: only an `admin` may stop one answer.
  String role = 'user';

  /// The chats and answers of [models]' sends.
  final FakeOwuiChats chats = FakeOwuiChats();

  /// Answers every signed-in request as a sign-in proxy whose session
  /// expired does: a redirect to its sign-in page.
  bool turnAway = false;

  /// A sign-in proxy in front of the server: a request without this cookie
  /// (`name=value`) is sent to the proxy's sign-in page, health checks too.
  final String? proxyCookie;

  /// Lets every request through all the same.
  bool proxyOpen = false;

  /// Whether that proxy refuses with a 401, without a redirect, as Authelia
  /// does what asks for no page.
  bool proxyRefusesAtOnce = false;

  /// Another cookie it lets through.
  String? proxyAlsoTakes;

  /// Takes [other]'s sessions as its own, from now on: the same server
  /// reached another way (here, through a sign-in proxy).
  void shareSessionsOf(FakeOwuiAuthServer other) => _sessions = other._sessions;

  /// Ends every session server-side: their tokens are refused from now on.
  void revokeSessions() => _tokens.clear();

  /// How many sessions password sign-ins have been given.
  int get signIns => _issued;

  /// A session for [email], as a sign-in in a window would have made.
  String sessionFor(String email) {
    final token = _issue('fake-window-token');
    _tokens[token] = email;
    return token;
  }

  /// While set, every request waits for it before it is answered.
  Future<void>? hold;

  /// While set, a read of a chat (`GET /api/v1/chats/{id}`) waits for it before
  /// it is answered with the chat as it is by then.
  Future<void>? holdChatReads;

  /// While set, a note update (`POST /api/v1/notes/{id}/update`) waits for
  /// it before its session is checked; [noteUpdateHeld] completes as one
  /// starts waiting.
  Future<void>? holdNoteUpdates;
  Completer<void> noteUpdateHeld = Completer<void>();

  /// Code execution (Run on a code block): whether it is on, and the engine
  /// `/api/config` reports (null: none reported).
  bool codeExecution = true;
  String? codeEngine;

  /// Each `POST /api/v1/utils/code/execute`: who sent it, and its code.
  final codeRuns = <({String email, String code})>[];

  /// What a run answers, in `execute_code_jupyter`'s shape.
  Map<String, dynamic> codeRunOutput = const <String, dynamic>{
    'stdout': '',
    'stderr': '',
    'result': '',
  };

  /// While set, a run waits for it before it is answered; [codeRunHeld]
  /// completes when one starts waiting.
  Completer<void>? holdCodeRun;
  final Completer<void> codeRunHeld = Completer<void>();

  /// A run's connection drops once its code has arrived, unanswered (the
  /// server went away mid-run).
  bool dropCodeRun = false;

  /// A run is answered with this status instead (a proxy in front of the
  /// server giving up on it, say).
  int? codeRunStatus;

  /// Completed, and cleared, when a request starts waiting on [hold].
  Completer<void>? onHeld;

  /// While set, the next `/health` asked over this plain listener is sent
  /// to the https address on the same host and port, once.
  bool redirectHealthToHttpsOnce = false;

  /// Every request's headers, lower-case names, in arrival order.
  final List<Map<String, String>> headersSeen = <Map<String, String>>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<FakeOwuiAuthServer> start({
    required Map<String, ({String id, String name, String password})> users,
    Set<String> twoStep = const <String>{},
    String? proxyCookie,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeOwuiAuthServer._(server, users, twoStep, proxyCookie);
    server.listen((request) => unawaited(fake._handle(request)));
    return fake;
  }

  /// The Open WebUI version the server reports; below 0.9 the core sends
  /// the legacy request shape, saving the pending turn first.
  String version = '0.13.1';

  /// While set, a proxy in front answers every request with this status: it
  /// could not reach the server.
  int? gatewayStatus;

  /// Whether it takes sign-ins from apps through its own page (0.14.2 and
  /// later), and the `Cookie` of each request for one it accepted.
  bool webSignIn = false;
  final webSignInsAccepted = <String?>[];

  /// The folders `GET /api/v1/folders/` lists.
  List<Map<String, dynamic>> folders = const <Map<String, dynamic>>[];

  /// While set, a read of one of them waits for it.
  Completer<void>? holdFolder;

  /// What such a read says of it, where that is not what the list has.
  Map<String, dynamic> Function(Map<String, dynamic> folder)? folderNow;

  /// `features.enable_context_compaction` in `/api/config`.
  bool contextCompaction = false;

  /// `audio.tts.engine` in `/api/config` (`''`: the browser's voices).
  String? ttsEngine;

  Future<void> close() {
    chats._close();
    final run = holdCodeRun;
    if (run != null && !run.isCompleted) run.complete();
    final settings = holdSettings;
    if (settings != null && !settings.isCompleted) settings.complete();
    final models = holdModels;
    if (models != null && !models.isCompleted) models.complete();
    final config = holdConfig;
    if (config != null && !config.isCompleted) config.complete();
    final machines = holdMachines;
    if (machines != null && !machines.isCompleted) machines.complete();
    final permissionsHold = holdPermissions;
    if (permissionsHold != null && !permissionsHold.isCompleted) {
      permissionsHold.complete();
    }
    return _server.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    if (httpsOnly && request.method == 'POST') {
      await request.drain<void>();
      response
        ..statusCode = 301
        ..headers.set(
          'location',
          '${request.requestedUri.replace(scheme: 'https')}',
        );
      return response.close();
    }
    Future<void> json(Object? body, [int status = 200]) async {
      response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await response.close();
    }

    final path = request.uri.path;
    if (models.isNotEmpty &&
        path.startsWith('/ws/socket.io') &&
        request.uri.queryParameters['sid'] == null) {
      chats._handshake(request.uri.queryParameters['transport'] ?? '');
    }
    if (chats._stopped) {
      // The server process is gone: the connection drops unanswered.
      final socket = await response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    requests.add('${request.method} $path');
    onRequest?.call(requests.last);
    final seen = <String, String>{};
    request.headers.forEach((name, values) => seen[name] = values.join(','));
    headersSeen.add(seen);
    if (redirectHealthToHttpsOnce && path == '/health') {
      redirectHealthToHttpsOnce = false;
      await request.drain<void>();
      response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(
          HttpHeaders.locationHeader,
          'https://127.0.0.1:${_server.port}/health',
        );
      return response.close();
    }
    if (gatewayStatus case final status?) {
      await request.drain<void>();
      response
        ..statusCode = status
        ..headers.contentType = ContentType.html
        ..write('<html><body>Bad gateway</body></html>');
      return response.close();
    }
    final accepted = proxyAccepts;
    final renewed =
        accepted != null &&
        (request.headers.value('cookie') ?? '').contains(accepted);
    if (proxyRefuses && !renewed) {
      await request.drain<void>();
      response
        ..statusCode = 200
        ..headers.contentType = ContentType.html
        ..write('<html><body>Sign in to continue</body></html>');
      return response.close();
    }
    final held = hold;
    if (held != null) {
      final reached = onHeld;
      onHeld = null;
      reached?.complete();
      await held;
    }
    if (holdChatReads case final chatHold?
        when request.method == 'GET' &&
            RegExp(r'^/api/v1/chats/chat-[^/]+$').hasMatch(path)) {
      await chatHold;
    }
    if (holdNoteUpdates case final noteHold?
        when path.startsWith('/api/v1/notes/') && path.endsWith('/update')) {
      if (!noteUpdateHeld.isCompleted) noteUpdateHeld.complete();
      await noteHold;
    }
    final proxy = proxyCookie;
    if (proxy != null &&
        !proxyOpen &&
        ![proxy, ?proxyAlsoTakes].any(
          (request.headers.value(HttpHeaders.cookieHeader) ?? '').contains,
        )) {
      await request.drain<void>();
      if (path == '/oauth2/start') {
        response
          ..headers.contentType = ContentType.html
          ..write('<html><body>Proxy sign-in</body></html>');
        await response.close();
        return;
      }
      response
        ..statusCode = proxyRefusesAtOnce
            ? HttpStatus.unauthorized
            : HttpStatus.found
        ..headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${_server.port}/oauth2/start',
        );
      await response.close();
      return;
    }
    if (path == '/health') return json(<String, dynamic>{'status': true});
    if (path == '/api/version') {
      return json(<String, dynamic>{'version': version});
    }
    if (path == '/api/v1/machines/') await holdMachines?.future;
    if (path == '/api/config') {
      await holdConfig?.future;
      if (configBroken) return json(<String, dynamic>{}, 500);
      return json(<String, dynamic>{
        'status': true,
        'name': 'Open WebUI',
        'version': version,
        'default_locale': '',
        if (defaultModels.isNotEmpty) 'default_models': defaultModels.join(','),
        'oauth': <String, dynamic>{'providers': <String, dynamic>{}},
        'features': <String, dynamic>{
          'auth': true,
          'auth_trusted_header': false,
          'enable_ldap': false,
          if (directConnections) ...{
            'enable_direct_connections': true,
            'enable_direct_integrations': true,
          },
          'enable_api_key': true,
          'enable_signup': false,
          'enable_login_form': true,
          'enable_websocket': models.isNotEmpty && !chats.servesPolling,
          'enable_code_execution': codeExecution,
          'enable_context_compaction': contextCompaction,
          if (request.headers.value('authorization') != null)
            ...accountFeatures,
        },
        if (codeEngine != null) 'code': <String, dynamic>{'engine': codeEngine},
        if (ttsEngine != null)
          'audio': {
            'tts': {'engine': ttsEngine},
          },
      });
    }
    if (path == '/api/v1/auths/sessions/requests') {
      await request.drain<void>();
      if (!webSignIn) {
        return json(<String, dynamic>{'detail': 'Not Found'}, 404);
      }
      webSignInsAccepted.add(request.headers.value('cookie'));
      final n = '${webSignInsAccepted.length}'.padLeft(12, '0');
      return json(<String, dynamic>{
        'session_id': '00000000-0000-4000-8000-$n',
      });
    }
    if (path == '/api/v1/auths/signin' && request.method == 'POST') {
      final body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      final email = body['email'] as String?;
      final user = _users[email];
      if (email == null ||
          user == null ||
          (_changedPasswords[email] ?? user.password) != body['password']) {
        return json(<String, dynamic>{
          'detail': 'The email or password provided is incorrect.',
        }, 400);
      }
      if (_twoStep.contains(email)) {
        final challenge = _issue('fake-challenge');
        _challenges[challenge] = email;
        return json(<String, dynamic>{
          'next_step': 'verify',
          'challenge_token': challenge,
          'expires_in': 300,
        });
      }
      final token = sessionRoutes.enabled
          ? sessionRoutes._signIn(this, email)
          : nextToken ?? _issue('fake-token');
      nextToken = null;
      _tokens[token] = email;
      lastIssued = token;
      return json(<String, dynamic>{
        ..._user(email),
        'token': token,
        'token_type': 'Bearer',
        'expires_at': null,
      });
    }
    if (path == '/api/v1/auths/mfa/verify' && request.method == 'POST') {
      final body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      final email = _challenges.remove(body['challenge_token']);
      if (email == null) {
        return json(<String, dynamic>{'detail': 'Challenge expired'}, 401);
      }
      final token = _issue('fake-token');
      _tokens[token] = email;
      return json(<String, dynamic>{'token': token});
    }

    if (turnAway) {
      await request.drain<void>();
      // The proxy's own sign-in page is served, not sent to itself again.
      if (path == '/oauth2/start') {
        response
          ..headers.contentType = ContentType.html
          ..write('<html><body>Proxy sign-in</body></html>');
        return response.close();
      }
      response
        ..statusCode = HttpStatus.found
        ..headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${_server.port}/oauth2/start',
        );
      await response.close();
      return;
    }

    if (models.isNotEmpty && path.startsWith('/ws/socket.io')) {
      return chats._socket(request);
    }
    final bearer = request.headers.value('authorization');
    final token = bearer != null && bearer.startsWith('Bearer ')
        ? bearer.substring(7)
        : null;
    final email = token == null ? null : _tokens[token];
    if (sessionRoutes.enabled &&
        request.method == 'POST' &&
        path.startsWith('/api/v1/auths/sessions')) {
      final body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      final answer = sessionRoutes._answer(this, path, email: email, body: body);
      return json(answer ?? {'detail': 'Invalid refresh token.'}, answer == null ? 401 : 200);
    }
    if (email == null) {
      await request.drain<void>();
      final refusal = request.method == 'GET'
          ? chats._shareRefusedToNobody(path)
          : null;
      // `utils/auth.py`: no token, or one it no longer takes.
      return json(<String, dynamic>{
        'detail':
            refusal ??
            (token == null ? 'Not authenticated' : '401 Unauthorized'),
      }, 401);
    }
    // Open WebUI's `routers/utils.py`: 403 while code execution is off,
    // 400 for any engine but Jupyter.
    if (path == '/api/v1/utils/code/execute' && request.method == 'POST') {
      final body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      if (!codeExecution) {
        return json(<String, dynamic>{
          'detail': 'Code execution is disabled',
        }, 403);
      }
      if (codeEngine != 'jupyter') {
        return json(<String, dynamic>{
          'detail': 'Code execution engine not supported',
        }, 400);
      }
      codeRuns.add((email: email, code: body['code'] as String));
      final held = holdCodeRun;
      if (held != null) {
        if (!codeRunHeld.isCompleted) codeRunHeld.complete();
        await held.future;
      }
      if (codeRunStatus case final status?) {
        return json(<String, dynamic>{'detail': 'Gateway Timeout'}, status);
      }
      if (dropCodeRun) {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      return json(codeRunOutput);
    }
    if (models.isNotEmpty &&
        await chats._handle(request, path, _users[email]!, version)) {
      chats._tellStored();
      return;
    }
    // Open WebUI's `update_password`: the current password is checked, the
    // new one stored, and the account's session stamp moves on, which ends
    // every session of the user, this one too.
    if (path == '/api/v1/auths/update/password' && request.method == 'POST') {
      final body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      final current = _changedPasswords[email] ?? _users[email]!.password;
      if (body['password'] != current) {
        return json(<String, dynamic>{'detail': 'Incorrect password'}, 400);
      }
      _changedPasswords[email] = body['new_password'] as String;
      _tokens.removeWhere((_, owner) => owner == email);
      return json(true);
    }
    if (path.startsWith('/api/v1/notes/')) {
      return fakeOwuiNoteRoute(
        request,
        notesOf(email),
        _notes.values,
        _users[email]!.id,
        json,
      );
    }
    if (path == '/api/v1/models/model' && request.method == 'GET') {
      final record = modelRecords[request.uri.queryParameters['id']];
      return record == null ? json(null, 404) : json(record);
    }
    if (path == '/api/v1/models/model/update' && request.method == 'POST') {
      final form =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      final record = modelRecords[form['id']];
      if (record == null) return json(null, 404);
      if (record['write_access'] != true) return json(null, 403);
      record['params'] = form['params'];
      return json(record);
    }
    if (directConnections &&
        path == '/api/v1/users/user/settings/update' &&
        request.method == 'POST') {
      final patch =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      final settings = _settings.putIfAbsent(email, () => <String, dynamic>{});
      settings.addAll(patch);
      return json(settings);
    }
    await request.drain<void>();
    if (path == '/api/v1/auths/' || path == '/api/v1/auths') {
      final hold = holdSessionCheck;
      if (hold != null) {
        holdSessionCheck = null;
        if (!sessionChecked.isCompleted) sessionChecked.complete();
        await hold.future;
      }
      return json(_user(email));
    }
    if (path.startsWith('/api/v1/auths/signout')) {
      signedOut.add(email);
      _signOuts.add(null);
      _tokens.remove(token);
      return json(<String, dynamic>{'status': true});
    }
    if (path == '/api/v1/folders/') return json(folders);
    final folder = request.method == 'GET'
        ? folders.where((it) => path == '/api/v1/folders/${it['id']}').firstOrNull
        : null;
    if (folder != null) {
      await holdFolder?.future;
      return json(folderNow?.call(folder) ?? folder);
    }
    if (path == '/api/v1/files/' && request.method == 'POST') {
      return json(<String, dynamic>{'id': 'file-${++_filesUploaded}'});
    }
    if (path == '/api/v1/tools/' || path == '/api/v1/tools') {
      return json(tools);
    }
    if (path == '/api/models' || path == '/api/v1/models') {
      final broken = modelsBroken;
      if (holdModels case final hold?) {
        if (!modelsAsked.isCompleted) modelsAsked.complete();
        await hold.future;
      }
      if (broken) return json(<String, dynamic>{}, 500);
      return json(<String, dynamic>{
        'data': <Object>[
          for (final id in models)
            <String, dynamic>{
              'id': id,
              'name': modelNames[id] ?? id,
              'object': 'model',
              if (modelCapabilities[id] case final set?)
                'info': {
                  'meta': {'capabilities': set},
                },
              'owned_by': 'openai',
              'filters': [
                for (final id in modelFilters[id] ?? const <String>[])
                  {'id': id, 'name': id},
              ],
            },
        ],
      });
    }
    if (path == '/api/v1/users/user/settings' && request.method == 'GET') {
      if (settingsBroken || (settingsRefused?.call() ?? false)) {
        return json(<String, dynamic>{}, 500);
      }
      if (holdSettings case final hold?) {
        if (!(settingsPass?.call() ?? false)) {
          if (!settingsAsked.isCompleted) settingsAsked.complete();
          await hold.future;
        }
      }
      return json(<String, dynamic>{
        'ui': <String, dynamic>{},
        if (directConnections) ...?_settings[email],
      });
    }
    if (path == '/api/v1/users/permissions') {
      if (holdPermissions case final hold?) {
        if (!permissionsAsked.isCompleted) permissionsAsked.complete();
        await hold.future;
      }
      return json(permissions);
    }
    if (path.endsWith('/settings') || path.endsWith('/permissions')) {
      return json(<String, dynamic>{});
    }
    return json(request.method == 'GET' ? <Object>[] : <String, dynamic>{});
  }

  var _filesUploaded = 0;

  Map<String, dynamic> _user(String email) {
    final user = _users[email]!;
    return <String, dynamic>{
      'id': user.id,
      'email': email,
      'name': user.name,
      'role': role,
      'profile_image_url': '/user.png',
      'permissions': <String, dynamic>{},
    };
  }
}

/// A server's sessions, by token, and how many tokens it has issued: shared
/// by every listener of that one server ([FakeOwuiAuthServer.shareSessionsOf]).
final class _Sessions {
  final Map<String, String> tokens = <String, String>{};
  var issued = 0;
}
