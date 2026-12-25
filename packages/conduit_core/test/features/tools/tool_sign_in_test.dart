import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, HttpHeaders, SocketException;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/tool_sign_in.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/tools_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ferry = 'server:mcp:ferry';
const _callback = 'https://public.example/oauth/clients/mcp:ferry/callback';

/// The server's answers, by path; it records what it was asked.
final class _Server implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  bool signedIn = false;
  Future<void>? hold;

  /// A request came while [hold] was on.
  final arrived = Completer<void>();
  ResponseBody Function() authorize = () => redirect(signIn());
  ResponseBody Function()? callback;

  /// What a proxy in front answers a sign-in's request with, if anything.
  ResponseBody? Function(Uri uri)? proxy;
  bool listFails = false;
  int signOutStatus = 200;

  /// Whether the user is signed out once asked for it, whatever the answer.
  bool signOutWorks = true;

  /// The tool lists asked for, answered when a test says, once set.
  List<Completer<ResponseBody>>? lists;

  static ResponseBody list({required bool signedIn}) => json(200, [
    {'id': _ferry, 'name': 'Ferry desk', 'authenticated': signedIn},
  ]);

  static String signIn({
    String site = 'https://login.example/authorize',
    String callback = _callback,
    String state = 'state-1',
  }) => Uri.parse(site)
      .replace(queryParameters: {'redirect_uri': callback, 'state': state})
      .toString();

  static ResponseBody redirect(
    String location, {
    List<String> cookies = const [
      'other=1; path=/',
      'owui-session=synthetic-session; path=/; httponly; samesite=lax',
    ],
  }) => ResponseBody.fromString(
    '',
    302,
    headers: {
      HttpHeaders.locationHeader: [location],
      HttpHeaders.setCookieHeader: cookies,
    },
  );

  static ResponseBody json(int status, Object body) => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  List<RequestOptions> asked(String end) => [
    for (final request in requests)
      if (request.uri.path.endsWith(end)) request,
  ];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (hold case final hold?) {
      if (!arrived.isCompleted) arrived.complete();
      await hold;
    }
    final path = options.uri.path;
    if (path.contains('/oauth/clients/')) {
      if (proxy?.call(options.uri) case final answer?) return answer;
    }
    if (path.endsWith('/authorize')) return authorize();
    if (options.method == 'DELETE') {
      if (signOutWorks) signedIn = false;
      return json(signOutStatus, signOutStatus == 200 ? true : {'detail': 'x'});
    }
    if (path.endsWith('/callback')) {
      if (callback != null) return callback!();
      signedIn = true;
      return redirect('https://public.example/', cookies: const []);
    }
    if (lists case final lists?) {
      final asked = Completer<ResponseBody>();
      lists.add(asked);
      return asked.future;
    }
    if (listFails) throw SocketException('unreachable');
    return list(signedIn: signedIn);
  }

  @override
  void close({bool force = false}) {}
}

final class _SignedIn extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'the-token');
}

/// The app's own list, read from the server and never from the device.
final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() => ref.read(toolsServiceProvider)!.getTools();
}

final class _Storage implements OptimizedStorageService {
  @override
  Future<void> saveLocalTools(List<Tool> tools) async {}

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);

final class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();
  void change() => state = Object();
}

void main() {
  group('a navigation during a tool\'s sign-in (shared cases)', () {
    final fixture =
        jsonDecode(
              File(
                'test/fixtures/tool_sign_in_navigation.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    String of(Map<String, dynamic> c, String key) =>
        (c[key] ?? fixture[key]) as String;
    for (final c in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
      test(c['case'], () {
        check(
          classifyToolSignInNavigation(
            c['url'] as String,
            callback: of(c, 'callback'),
            signInUrl: of(c, 'signIn'),
          ).name,
        ).equals(c['expected'] as String);
      });
    }
  });

  test('only an MCP server the user signs in to themselves needs it', () {
    Tool tool(Map<String, Object?> json) =>
        Tool.fromJson({'name': 'n', ...json});
    check(tool({'id': _ferry, 'authenticated': false}).needsSignIn).isTrue();
    check(tool({'id': _ferry, 'authenticated': true}).needsSignIn).isFalse();
    check(tool({'id': _ferry}).needsSignIn).isFalse();
    check(
      tool({
        'id': _ferry,
        'authenticated': false,
        'auth_type': 'system_oauth',
      }).needsSignIn,
    ).isFalse();
    for (final authenticated in [true, false]) {
      final kept = Tool.fromJson(
        tool({'id': _ferry, 'authenticated': authenticated}).toJson(),
      );
      check((kept.signedIn, kept.needsSignIn))
          .equals((authenticated, !authenticated));
    }
    check(tool({'id': _ferry}).signedIn).isFalse();
  });

  group('a sign-in', () {
    late _Server server;
    late ProviderContainer container;
    ToolSignIns signIns() => container.read(toolSignInProvider.notifier);

    setUp(() async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      server = _Server();
      const config = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://chat.example',
        customHeaders: {'X-Key': 'the-key', 'Cookie': 'proxy=the-proxy'},
      );
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      final api = ApiService(
        serverConfig: config,
        workerManager: workers,
        authToken: 'the-token',
      )..dio.httpClientAdapter = server;
      container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(_SignedIn.new),
          apiServiceProvider.overrideWithValue(api),
          activeServerProvider.overrideWith((ref) async => config),
          currentUserProvider2.overrideWithValue(
            const User(id: 'u', username: 'u', email: 'u@example.com', role: 'user'),
          ),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_epoch),
          ),
          toolsListProvider.overrideWith(_Tools.new),
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await container.read(activeServerProvider.future);
      await container.read(toolsListProvider.future);
      container.listen(toolSignInProvider, (_, _) {});
      server.requests.clear();
    });

    Future<ToolSignInFailure?> failure(Future<Object?> run) async {
      try {
        await run;
        return null;
      } on ToolSignInException catch (error) {
        return error.failure;
      }
    }

    String answer({String state = 'state-1', String query = 'code=c%2F1'}) =>
        '$_callback?$query&state=$state';

    test('is asked for and finished by the app\'s own client, the page '
        'getting nothing of the account', () async {
      final started = await signIns().begin(_ferry);
      check(started.callback).equals(_callback);
      check(started.signInUrl.host).equals('login.example');
      for (final secret in ['the-token', 'the-key', 'the-proxy', 'synthetic']) {
        check(started.signInUrl.toString()).not((it) => it.contains(secret));
      }

      final tool = await signIns().complete(answer());
      check(tool.needsSignIn).isFalse();

      final asked = server.asked('/authorize').single;
      check(asked.uri.host).equals('chat.example');
      check(asked.followRedirects).isFalse();
      final finished = server.asked('/callback').single;
      check(finished.uri.host).equals('chat.example');
      check(finished.uri.query).equals('code=c%2F1&state=state-1');
      check(finished.headers['Authorization']).equals('Bearer the-token');
      check(finished.headers['X-Key']).equals('the-key');
      check(
        finished.headers['Cookie'],
      ).equals('proxy=the-proxy; owui-session=synthetic-session');
      // The session is this request's only.
      check(
        server.requests.last.headers['Cookie'],
      ).equals('proxy=the-proxy');
    });

    group('behind a proxy that redirects the server\'s address', () {
      const endpoint = '/oauth/clients/mcp:ferry/authorize';
      ResponseBody moved(String to) => _Server.redirect(to, cookies: const []);

      test('goes where the proxy keeps the same endpoint, with the account\'s '
          'credentials', () async {
        server.proxy = (uri) => uri.path.startsWith('/webui/')
            ? null
            : moved('${uri.replace(path: '/webui${uri.path}')}');
        await signIns().begin(_ferry);
        check(await failure(signIns().complete(answer()))).isNull();

        for (final (end, cookie) in [
          ('/authorize', 'proxy=the-proxy'),
          ('/callback', 'proxy=the-proxy; owui-session=synthetic-session'),
        ]) {
          final asked = server.asked(end);
          check(asked.map((r) => r.uri.path.startsWith('/webui/')))
              .deepEquals([false, true]);
          check(asked.last.uri.query).equals(asked.first.uri.query);
          for (final request in asked) {
            check(request.headers['Authorization']).equals('Bearer the-token');
            check(request.headers['X-Key']).equals('the-key');
            check(request.headers['Cookie']).equals(cookie);
          }
        }
      });

      for (final (what, to) in [
        ('another host', 'https://elsewhere.example$endpoint'),
        ('no encryption', 'http://chat.example$endpoint'),
        ('another port', 'https://chat.example:8443$endpoint'),
        ('a page of its own', 'https://chat.example/login?next=$endpoint'),
      ]) {
        test('does not follow it to $what', () async {
          server.proxy = (_) => moved(to);
          check(
            await failure(signIns().begin(_ferry)),
          ).equals(ToolSignInFailure.notFinished);
          check(server.requests).length.equals(1);
        });
      }

      test('follows it from http to https', () async {
        final workers = WorkerManager();
        addTearDown(workers.dispose);
        final api = ApiService(
          serverConfig: const ServerConfig(
            id: 'a',
            name: 'A',
            url: 'http://chat.example',
          ),
          workerManager: workers,
          authToken: 'the-token',
        )..dio.httpClientAdapter = server;
        server.proxy = (uri) => uri.isScheme('https')
            ? null
            : moved('${uri.replace(scheme: 'https', port: 443)}');
        final started = await api.beginToolSignIn(
          'ferry',
          authSnapshot: api.captureAuthSnapshot(),
        );
        check(started?.signInUrl.host).equals('login.example');
        check([
          for (final request in server.requests)
            (request.uri.scheme, request.headers['Authorization']),
        ]).deepEquals([
          ('http', 'Bearer the-token'),
          ('https', 'Bearer the-token'),
        ]);
      });

      test('takes the sign-in\'s cookie along once, however often it is '
          'redirected', () async {
        final workers = WorkerManager();
        addTearDown(workers.dispose);
        final api = ApiService(
          serverConfig: const ServerConfig(
            id: 'a',
            name: 'A',
            url: 'https://chat.example',
          ),
          workerManager: workers,
          authToken: 'the-token',
        )..dio.httpClientAdapter = server;
        // To another path, then to the same with a slash.
        server.proxy = (uri) => switch (uri.path) {
          final path when path.endsWith('/') => null,
          final path when path.startsWith('/webui/') => moved(
            '${uri.replace(path: '$path/')}',
          ),
          final path => moved('${uri.replace(path: '/webui$path')}'),
        };
        await api.finishToolSignIn(
          'ferry',
          query: 'code=c&state=s',
          cookie: 'owui-session=synthetic-session',
          authSnapshot: api.captureAuthSnapshot(),
        );
        check(server.requests).length.equals(3);
        for (final request in server.requests) {
          check(request.headers['Cookie'])
              .equals('owui-session=synthetic-session');
          check(request.uri.query).equals('code=c&state=s');
        }
      });

      test('is not finished by an answer that names two places', () async {
        server.proxy = (_) => ResponseBody.fromString(
          '',
          302,
          headers: {
            HttpHeaders.locationHeader: [
              'https://chat.example$endpoint',
              'https://chat.example/webui$endpoint',
            ],
          },
        );
        check(
          await failure(signIns().begin(_ferry)),
        ).equals(ToolSignInFailure.notFinished);
        check(server.requests).length.equals(1);
      });

      test('gives up on one that goes round in circles', () async {
        server.proxy = (uri) => moved('$uri');
        check(
          await failure(signIns().begin(_ferry)),
        ).equals(ToolSignInFailure.notFinished);
        check(server.requests).length.equals(6);
      });

      test('leaves a sign-in site on the server\'s own host to the page',
          () async {
        server.authorize = () => _Server.redirect(
          _Server.signIn(site: 'https://chat.example/sso/authorize'),
        );
        final started = await signIns().begin(_ferry);
        check(started.signInUrl.path).equals('/sso/authorize');
        check(server.requests).length.equals(1);
      });
    });

    test('takes its callback once', () async {
      await signIns().begin(_ferry);
      final first = signIns().complete(answer());
      check(
        await failure(signIns().complete(answer())),
      ).equals(ToolSignInFailure.expired);
      await first;
      check(server.asked('/callback')).length.equals(1);
    });

    test('is left waiting by another\'s callback', () async {
      await signIns().begin(_ferry);
      for (final other in [
        answer(state: 'state-0'),
        'https://chat.example/oauth/clients/mcp:ferry/callback?code=c&state=state-1',
        '$_callback?code=c',
        '$_callback?code=c&state=state-1&state=state-1',
      ]) {
        check(
          await failure(signIns().complete(other)),
        ).equals(ToolSignInFailure.expired);
      }
      check(server.asked('/callback')).isEmpty();
      check(await failure(signIns().complete(answer()))).isNull();
    });

    test('declined, or ended without a code, sends the server nothing',
        () async {
      for (final (query, expected) in [
        ('error=access_denied', ToolSignInFailure.declined),
        ('error=server_error', ToolSignInFailure.notFinished),
        ('x=1', ToolSignInFailure.notFinished),
      ]) {
        await signIns().begin(_ferry);
        check(
          await failure(signIns().complete(answer(query: query))),
        ).equals(expected);
        check(container.read(toolSignInProvider)).isNull();
      }
      check(server.asked('/callback')).isEmpty();
    });

    test('counts only once the server lists the tool as signed in', () async {
      server.callback = () => _Server.redirect(
        'https://public.example/?error=no',
        cookies: const [],
      );
      await signIns().begin(_ferry);
      check(
        await failure(signIns().complete(answer())),
      ).equals(ToolSignInFailure.notFinished);

      // An answer lost on the way back is not an answer of no.
      server.callback = () {
        server.signedIn = true;
        throw const FormatException('connection lost');
      };
      await signIns().begin(_ferry);
      check(await failure(signIns().complete(answer()))).isNull();
      check(server.asked('/callback')).length.equals(2);
    });

    test('says the server was out of reach when that is all it knows, and not '
        'when the list came through', () async {
      server.listFails = true;
      await signIns().begin(_ferry);
      await check(signIns().complete(answer())).throws<ApiError>();

      server.listFails = false;
      server.callback = () {
        server.signedIn = true;
        throw const FormatException('connection lost');
      };
      await signIns().begin(_ferry);
      check(await failure(signIns().complete(answer()))).isNull();
    });

    group('whose outcome could not be read', () {
      tearDown(ConnectivityService.debugResetTrafficSignals);
      final address = Uri.parse('https://chat.example');
      bool needsSignIn() =>
          container.read(toolsListProvider).requireValue.single.needsSignIn;

      Future<void> loseTheAnswer() async {
        server
          ..listFails = true
          ..callback = () {
            server.signedIn = true;
            throw const SocketException('connection lost');
          };
        await signIns().begin(_ferry);
        await check(signIns().complete(answer())).throws<ApiError>();
        server.requests.clear();
      }

      test('shows once the server answers anything again, read once', () async {
        await loseTheAnswer();
        await pumpEventQueue();
        check(server.requests).isEmpty();
        check(needsSignIn()).isTrue();

        server.listFails = false;
        for (final other in [
          'https://other.example',
          'https://chat.example/other',
        ]) {
          ConnectivityService.noteSuccessfulTraffic(Uri.parse(other));
          await pumpEventQueue();
          check(server.requests).isEmpty();
        }

        ConnectivityService.noteSuccessfulTraffic(address);
        await pumpEventQueue();
        check(needsSignIn()).isFalse();
        // Not the callback again, and the list only once.
        ConnectivityService.noteSuccessfulTraffic(address);
        await pumpEventQueue();
        check(server.requests).length.equals(1);
        check(server.asked('/callback')).isEmpty();
      });

      test('is not read again and again when that fails too', () async {
        await loseTheAnswer();
        for (var i = 0; i < 3; i++) {
          ConnectivityService.noteSuccessfulTraffic(address);
          await pumpEventQueue();
        }
        check(server.requests).length.equals(1);
        check(needsSignIn()).isTrue();
      });

      test('is no longer read for once another session took over', () async {
        await loseTheAnswer();
        container.read(_epoch.notifier).change();
        await pumpEventQueue();
        server.requests.clear();
        ConnectivityService.noteSuccessfulTraffic(address);
        await pumpEventQueue();
        check(server.requests).isEmpty();
      });
    });

    for (final (startsFirst, endsFirst, otherFails, ownFails) in [
      for (final startsFirst in [true, false])
        for (final endsFirst in [true, false])
          for (final otherFails in [true, false])
            for (final ownFails in [true, false])
              (startsFirst, endsFirst, otherFails, ownFails),
    ]) {
      test('goes by its own reading of the tools, which '
          '${ownFails ? 'fails' : 'works'}, whatever another does that starts '
          '${startsFirst ? 'before' : 'after'} it, ends '
          '${endsFirst ? 'before' : 'after'} it and '
          '${otherFails ? 'fails' : 'works'}', () async {
        final tools = container.read(toolsListProvider.notifier);
        final asked = server.lists = <Completer<ResponseBody>>[];
        await signIns().begin(_ferry);
        late Future<void> other;
        if (startsFirst) {
          other = tools.refresh();
          await pumpEventQueue();
        }
        final signedIn = signIns().complete(answer());
        final outcome = signedIn.then<Object?>((t) => t, onError: (e, _) => e);
        await pumpEventQueue();
        if (!startsFirst) {
          other = tools.refresh();
          await pumpEventQueue();
        }
        final [first, second] = asked;
        final (theirs, own) = startsFirst ? (first, second) : (second, first);
        void endOther() => otherFails
            ? theirs.completeError(const SocketException('unreachable'))
            // One that asked before the sign-in lists it as wanting one.
            : theirs.complete(_Server.list(signedIn: !startsFirst));

        if (endsFirst) {
          endOther();
          await other;
        }
        ownFails
            ? own.completeError(const SocketException('unreachable'))
            : own.complete(_Server.list(signedIn: true));
        // Not held up by the other.
        final result = await outcome;
        if (ownFails) {
          check(result).isA<ApiError>();
        } else {
          check(result).isA<Tool>().has((t) => t.needsSignIn, 'needs').isFalse();
        }
        if (!endsFirst) {
          endOther();
          await other;
        }

        final listed = container.read(toolsListProvider);
        check(listed.hasError).isFalse();
        check(listed.value).isNotNull().single
            .has((t) => t.needsSignIn, 'needs')
            .equals(ownFails && (otherFails || startsFirst));
      });
    }

    for (final (what, body) in [
      ('no list', {'detail': 'Please sign in'}),
      ('a list of something else', ['Please sign in']),
      ('a list of objects that are no tools', [{'detail': 'Please sign in'}]),
    ]) {
      test('is not taken for unfinished when the answer is $what', () async {
        final asked = server.lists = <Completer<ResponseBody>>[];
        await signIns().begin(_ferry);
        final signedIn = failure(signIns().complete(answer()));
        final refused = check(signedIn).throws<ApiError>(
          (it) => it.has((e) => e.type, 'type').equals(ApiErrorType.network),
        );
        await pumpEventQueue();
        asked.single.complete(_Server.json(200, body));
        await refused;
        check(container.read(toolsListProvider).value).isNotNull().length.equals(1);
      });
    }

    test('is given up ten minutes later', () async {
      await signIns().begin(_ferry);
      await withClock(
        Clock.fixed(clock.now().add(const Duration(minutes: 10))),
        () async => check(
          await failure(signIns().complete(answer())),
        ).equals(ToolSignInFailure.expired),
      );
      check(server.asked('/callback')).isEmpty();
    });

    test('ends when the account changes, before and after the server answers',
        () async {
      await signIns().begin(_ferry);
      container.read(_epoch.notifier).change();
      check(container.read(toolSignInProvider)).isNull();
      check(
        await failure(signIns().complete(answer())),
      ).equals(ToolSignInFailure.expired);

      final held = Completer<void>();
      server.hold = held.future;
      final beginning = failure(signIns().begin(_ferry));
      await server.arrived.future;
      container.read(_epoch.notifier).change();
      held.complete();
      check(await beginning).equals(ToolSignInFailure.superseded);
      check(container.read(toolSignInProvider)).isNull();
      check(server.asked('/callback')).isEmpty();
    });

    test('closed while it is asked for never opens', () async {
      final held = Completer<void>();
      server.hold = held.future;
      final first = failure(signIns().begin(_ferry));
      await server.arrived.future;
      final second = signIns().begin(_ferry);
      held.complete();
      check(await first).equals(ToolSignInFailure.expired);
      final started = await second;
      check(signIns().cancel(started.attempt)).isTrue();
      check(signIns().cancel(started.attempt)).isFalse();
      check(
        await failure(signIns().complete(answer())),
      ).equals(ToolSignInFailure.expired);
    });

    test('replaced by another to the same tool, can\'t end it', () async {
      final first = await signIns().begin(_ferry);
      final second = await signIns().begin(_ferry);
      // The server gives both the same address to come back to.
      check(second.callback).equals(first.callback);

      check(signIns().cancel(first.attempt)).isFalse();
      check(container.read(toolSignInProvider)).equals(second.attempt);
      check(await failure(signIns().complete(answer()))).isNull();
    });

    test('is ended when the tools, read again, say so', () async {
      for (final (why, status, works, listFails, ended) in [
        ('taken', 200, true, false, true),
        ('there was none any more', 404, true, false, true),
        ('no such route, or the database failed', 404, false, false, false),
        ('answered, and still there', 200, false, false, false),
        ('taken, then no list', 200, true, true, true),
        ('no word on it, then no list', 404, false, true, false),
        ('refused', 500, false, false, false),
      ]) {
        final tools = container.read(toolsListProvider.notifier);
        server
          ..signedIn = true
          ..listFails = false;
        await tools.refresh();
        container.read(selectedToolIdsProvider.notifier).set([_ferry, 'other']);
        server
          ..signOutStatus = status
          ..signOutWorks = works
          ..listFails = listFails
          ..requests.clear();

        var done = true;
        try {
          await signIns().signOut(_ferry);
        } on Exception {
          done = false;
        }
        check(because: why, done).equals(ended);
        final asked = server.requests.singleWhere((r) => r.method == 'DELETE');
        check(asked.uri.toString())
            .endsWith('/api/v1/auths/oauth/sessions/mcp%3Aferry');
        check(
          because: why,
          container.read(selectedToolIdsProvider),
        ).deepEquals([if (!ended) _ferry, 'other']);
        // Switched on again, it opens its sign-in.
        final tool = container.read(toolsListProvider).requireValue.single;
        check(because: why, (
          tool.signedIn,
          tool.needsSignIn,
        )).equals((!ended, ended));
      }
    });

    test('ending when another account took over is not said to have worked',
        () async {
      server.signedIn = true;
      await container.read(toolsListProvider.notifier).refresh();
      container.read(selectedToolIdsProvider.notifier).set([_ferry]);
      final held = Completer<void>();
      server.hold = held.future;
      final ending = failure(signIns().signOut(_ferry));
      await server.arrived.future;
      container.read(_epoch.notifier).change();
      held.complete();
      check(await ending).equals(ToolSignInFailure.superseded);
      check(container.read(selectedToolIdsProvider)).deepEquals([_ferry]);
    });

    test('is refused when the server can\'t start it, or names an address no '
        'page may open', () async {
      for (final (authorize, expected) in <(ResponseBody Function(), Object)>[
        (
          () => _Server.json(500, {'detail': 'Failed to re-register'}),
          ToolSignInFailure.notSetUp,
        ),
        (
          () => _Server.json(404, {'detail': 'Not Found'}),
          ToolSignInFailure.notSetUp,
        ),
        (
          () => _Server.redirect(
            _Server.signIn(site: 'http://127.0.0.1:9000/authorize'),
          ),
          ToolSignInFailure.notSetUp,
        ),
        // Not Open WebUI's answers: another scheme, a proxy's sign-in with
        // no session or another callback, a page.
        (
          () => _Server.redirect(_Server.signIn(site: 'intent://login/x')),
          ToolSignInFailure.notFinished,
        ),
        (
          () => _Server.redirect(_Server.signIn(), cookies: const []),
          ToolSignInFailure.notFinished,
        ),
        (
          () => _Server.redirect(
            _Server.signIn(callback: 'https://proxy.example/callback'),
          ),
          ToolSignInFailure.notFinished,
        ),
        (
          () => ResponseBody.fromString('<html></html>', 200),
          ToolSignInFailure.notFinished,
        ),
      ]) {
        server.authorize = authorize;
        check(await failure(signIns().begin(_ferry))).equals(
          expected as ToolSignInFailure,
        );
        check(container.read(toolSignInProvider)).isNull();
      }
      check(
        await failure(signIns().begin('ordinary-tool')),
      ).equals(ToolSignInFailure.notSetUp);
    });
  });
}
