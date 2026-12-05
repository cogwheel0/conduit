import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Open WebUI's admin user calls, answered with what a 0.13.5 server
/// answered (`test/fixtures/admin_users/`, invented people only).
void main() {
  test('only an admin is offered the panel; a role this app does not know '
      'is never one, and is never sent', () {
    check(openWebUiAdminPanelOffered(role: 'admin')).isTrue();
    for (final role in ['user', 'pending', 'superuser', 'Admin', '', null]) {
      check(because: '$role', openWebUiAdminPanelOffered(role: role)).isFalse();
    }
    check(OpenWebUiUserRole.parse('superuser')).isNull();
    check(OpenWebUiUserRole.parse('pending')).equals(OpenWebUiUserRole.pending);
  });

  test('a search without a column is sorted by name, as the server orders '
      'nothing then; without a search, oldest first', () {
    Map<String, Object> q(String query, [OpenWebUiUserSort? sort, int p = 1]) =>
        openWebUiUserListQuery(
          query: query,
          sort: sort,
          descending: true,
          page: p,
        );
    check(q('  ju ')).deepEquals({
      'query': 'ju',
      'order_by': 'name',
      'direction': 'asc',
      'page': 1,
    });
    check(q(''))
        .deepEquals({'order_by': 'created_at', 'direction': 'asc', 'page': 1});
    check(q('ju', OpenWebUiUserSort.lastActive, 0)).deepEquals({
      'query': 'ju',
      'order_by': 'last_active_at',
      'direction': 'desc',
      'page': 1,
    });
    check(OpenWebUiAdminUserPage.lastPageFor(36)).equals(2);
    check(OpenWebUiAdminUserPage.lastPageFor(30)).equals(1);
    check(OpenWebUiAdminUserPage.lastPageFor(0)).equals(1);
  });

  group('over the server', () {
    late ApiService api;
    late _Server server;
    late _Records records;

    setUp(() {
      records = _Records();
      DebugLogger.sink = records;
      addTearDown(() => DebugLogger.sink = const NullLogSink());
      addTearDown(ConnectivityService.debugResetTrafficSignals);
      api = ApiService(
        serverConfig: const ServerConfig(
          id: 'demo',
          name: 'Demo',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );
      server = _Server();
      api.dio.httpClientAdapter = server;
      api.updateAuthToken('session-token');
    });

    test('a page keeps only the shown fields of each person, and its total '
        'and page come from the answer', () async {
      server.answer('GET', '/api/v1/users/', 200, _fixture('users_page2'));
      final page = await api.getAdminUsers(
        sort: OpenWebUiUserSort.created,
        page: 2,
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(
        server.queries.single,
      ).deepEquals({'order_by': 'created_at', 'direction': 'asc', 'page': '2'});
      check(page.total).equals(36);
      check(page.page).equals(2);
      check(page.lastPage).equals(2);
      check(page.users.map((u) => u.name))
          .deepEquals([for (var n = 15; n <= 20; n++) 'Tide Station $n']);
      final first = page.users.first;
      check(first.email).equals('tide.station15@example.test');
      check(first.role).equals('user');
      check(first.createdAt).equals(1796452827);
      // The person's settings, OAuth subject, birthday and bio are not
      // kept anywhere this app can reach, nor printed.
      final kept = '$page $first ${page.users}';
      for (final private in [
        'tide.station15',
        'Tide Station',
        'synthetic-subject-0001',
        'tide-gauge',
        '1990-04-01',
        'synthetic-dark',
      ]) {
        check(because: private, kept).not((it) => it.contains(private));
      }
    });

    test('a person is read with their groups; an id the server does not '
        'know (its 400) is not found', () async {
      server.answer('GET', '/api/v1/users/u1', 200, {
        ..._fixture('user_detail'),
        'groups': [
          {'id': 'g1', 'name': 'Harbour Crew'},
        ],
      });
      final detail = await api.getAdminUser(
        'u1',
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(detail.user.name).equals('Juniper Vale');
      check(detail.groups).deepEquals([('g1', 'Harbour Crew')]);
      check(detail.isActive).isTrue();

      server.answer(
        'GET',
        '/api/v1/users/gone',
        400,
        _fixture('user_not_found'),
      );
      await check(
        api.getAdminUser('gone', authSnapshot: api.captureAuthSnapshot()),
      ).throws<OpenWebUiAdminException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAdminFailure.notFound),
      );
    });

    test('a 401 on an admin call asks /api/v1/auths/ once before it is told: '
        'no longer an admin, the session ended, or no answer', () async {
      Future<OpenWebUiAdminException> listFails() async {
        try {
          await api.getAdminUsers(authSnapshot: api.captureAuthSnapshot());
        } on OpenWebUiAdminException catch (e) {
          return e;
        }
        throw StateError('the list was read');
      }

      server.answer('GET', '/api/v1/users/', 401, _fixture('not_admin'));
      server.answer(
        'GET',
        '/api/v1/auths/',
        200,
        _fixture('session_user_demoted'),
      );
      var e = await listFails();
      check(e.failure).equals(OpenWebUiAdminFailure.notAdmin);
      check(e.observedRole).equals('user');
      check(server.asked.where((r) => r == 'GET /api/v1/auths/')).length
          .equals(1);

      server.answer('GET', '/api/v1/auths/', 401, {'detail': 'Invalid token'});
      e = await listFails();
      check(e.failure).equals(OpenWebUiAdminFailure.sessionExpired);

      server.lose('GET', '/api/v1/auths/');
      e = await listFails();
      check(e.failure).equals(OpenWebUiAdminFailure.unreachable);

      // A change refused with 401 was not made, whatever /auths/ says.
      server.answer(
        'POST',
        '/api/v1/users/u1/update',
        401,
        _fixture('not_admin'),
      );
      await check(
        api.setAdminUserRole(
          'u1',
          OpenWebUiUserRole.user,
          authSnapshot: api.captureAuthSnapshot(),
        ),
      ).throws<OpenWebUiAdminException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAdminFailure.refused),
      );
    });

    test(
      'a role change sends only the role, is made whatever its answer '
      'body says, refused on a 4xx, not known otherwise, and asked once',
      () async {
        Future<OpenWebUiAdminFailure?> set() async {
          try {
            await api.setAdminUserRole(
              'u1',
              OpenWebUiUserRole.user,
              authSnapshot: api.captureAuthSnapshot(),
            );
            return null;
          } on OpenWebUiAdminException catch (e) {
            return e.failure;
          }
        }

        server.answer(
          'POST',
          '/api/v1/users/u1/update',
          200,
          _fixture('set_role_made'),
        );
        check(await set()).isNull();
        check(server.bodies.single! as Map<String, Object>)
            .deepEquals({'role': 'user'});
        server.answerRaw('POST', '/api/v1/users/u1/update', 200, 'not json');
        check(await set()).isNull();
        server.answer(
          'POST',
          '/api/v1/users/u1/update',
          403,
          _fixture('primary_admin_refused'),
        );
        check(await set()).equals(OpenWebUiAdminFailure.refused);
        for (final status in [500, 502, 503, 504]) {
          server.answer('POST', '/api/v1/users/u1/update', status, {
            'detail': 'x',
          });
          check(
            because: '$status',
            await set(),
          ).equals(OpenWebUiAdminFailure.outcomeUnknown);
        }
        server.asked.clear();
        server.lose('POST', '/api/v1/users/u1/update');
        check(await set()).equals(OpenWebUiAdminFailure.outcomeUnknown);
        check(server.asked).deepEquals(['POST /api/v1/users/u1/update']);
      },
    );

    test('nothing about a person reaches a log', () async {
      server.answer('GET', '/api/v1/users/', 200, _fixture('users_page2'));
      await api.getAdminUsers(
        query: 'tide.station15@example.test',
        authSnapshot: api.captureAuthSnapshot(),
      );
      server.answer('GET', '/api/v1/users/u1', 200, _fixture('user_detail'));
      await api.getAdminUser('u1', authSnapshot: api.captureAuthSnapshot());
      server.answer('POST', '/api/v1/users/u1/update', 500, {
        'detail': 'juniper.vale@example.test',
      });
      await check(
        api.setAdminUserRole(
          'u1',
          OpenWebUiUserRole.user,
          authSnapshot: api.captureAuthSnapshot(),
        ),
      ).throws<OpenWebUiAdminException>();
      check(records.lines).isNotEmpty();
      final logged = records.lines.join('\n');
      for (final private in [
        'example.test',
        'Juniper',
        'Tide Station',
        'synthetic-subject-0001',
      ]) {
        check(because: private, logged).not((it) => it.contains(private));
      }
    });
  });

  group('the panel is offered', () {
    late Object session;
    late User? user;
    late ProviderContainer container;

    setUp(() {
      session = Object();
      user = const User(
        id: 'u1',
        username: 'avery',
        email: 'avery@example.test',
        role: 'admin',
      );
      container = ProviderContainer(
        overrides: [
          openWebUiAccountAvailableProvider.overrideWith((ref) => true),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
          currentUserProvider2.overrideWith((ref) => user),
        ],
      );
      addTearDown(container.dispose);
    });

    test('to an admin, until an admin call learns in this session that the '
        'role is gone; a new session asks its own user record', () {
      check(container.read(openWebUiAdminPanelOfferedProvider)).isTrue();
      container
          .read(openWebUiObservedRoleProvider.notifier)
          .observe(session, 'user');
      check(container.read(openWebUiAdminPanelOfferedProvider)).isFalse();

      // Signed in again (as an admin): what the last session learned is
      // not this one's.
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      check(container.read(openWebUiAdminPanelOfferedProvider)).isTrue();
    });

    test('by the signed-in role: an admin only, never a role the app does '
        'not know', () {
      for (final (role, offered) in [
        ('admin', true),
        ('user', false),
        ('pending', false),
        ('superuser', false),
      ]) {
        user = User(
          id: 'u1',
          username: 'u1',
          email: 'u1@example.test',
          role: role,
        );
        container.invalidate(currentUserProvider2);
        check(
          because: role,
          container.read(openWebUiAdminPanelOfferedProvider),
        ).equals(offered);
      }
    });

    test('never without an Open WebUI account in charge', () {
      final none = ProviderContainer(
        overrides: [
          openWebUiAccountAvailableProvider.overrideWith((ref) => false),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
          currentUserProvider2.overrideWith((ref) => user),
        ],
      );
      addTearDown(none.dispose);
      check(none.read(openWebUiAdminPanelOfferedProvider)).isFalse();
    });
  });
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/fixtures/admin_users/$name.json').readAsStringSync())
        as Map<String, dynamic>;

final class _Records implements LogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$level $scope $message $error $stackTrace');
}

final class _Raw {
  const _Raw(this.text);
  final String text;
}

/// Open WebUI's answers by method and path; a path set to [lose] fails as a
/// request whose answer never came back.
final class _Server implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final asked = <String>[];
  final queries = <Map<String, String>>[];
  final bodies = <Object?>[];

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  void answerRaw(String method, String path, int status, String body) =>
      answer(method, path, status, _Raw(body));

  void lose(String method, String path) => _lost.add('$method $path');

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    if (options.uri.path == '/api/v1/users/') {
      queries.add(options.uri.queryParameters);
    }
    if (options.method == 'POST') bodies.add(options.data);
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, body) = _answers[key] ?? (404, {'detail': 'Not Found'});
    return ResponseBody.fromString(
      body is _Raw ? body.text : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
