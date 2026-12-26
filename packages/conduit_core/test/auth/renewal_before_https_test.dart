import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

const _renewal = '/api/v1/auths/sessions/refresh';

/// What an http address answers when it is asked before a renewal.
enum _Address { isHttp, leadsToHttps, givesNoAnswer }

/// What renews an Open WebUI 0.14 session is held back as a password is.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  late _Front front;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions()
      ..users['ada@example.test'] = (id: 'user-a', password: 'invented-word');
    front = _Front(server);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> signedIn() async {
    await device.storage.saveServerConfigs([
      const ServerConfig(id: 'a', name: 'Reef', url: 'http://chat.example'),
    ]);
    await device.storage.setActiveServerId('a');
    final process = await device.start(openWebUi: front);
    check(
      await process.auth.login(
        'ada@example.test',
        'invented-word',
        rememberCredentials: true,
      ),
    ).isTrue();
    server.expireAccessTokens();
    front.asked.clear();
    return process;
  }

  test('a server that is on http is asked with nothing of the user\'s, and the '
      'session is renewed', () async {
    final process = await signedIn();
    final before = process.current.token;

    final user = await process.container
        .read(apiServiceProvider)!
        .getCurrentUser();

    check(user.id).equals('user-a');
    check(front.renewals).equals(1);
    check(process.current.token).isNotNull().not((it) => it.equals(before!));
    final question = front.asked.single;
    check(question.data).isNull();
    check(
      question.headers.keys
          .map((name) => name.toLowerCase())
          .where({'authorization', 'cookie'}.contains),
    ).isEmpty();
  });

  for (final address in [_Address.leadsToHttps, _Address.givesNoAnswer]) {
    test('an address that ${address.name}: the renewal is not sent, nobody is '
        'signed out, and it goes once the server answers', () async {
      final process = await signedIn();
      final before = process.current.token;
      front.address = address;
      final api = process.container.read(apiServiceProvider)!;

      await check(api.getCurrentUser()).throws<DioException>();

      check(front.asked).isNotEmpty();
      check(front.renewals).equals(0);
      check(process.current.token).equals(before);
      check(await device.storage.getSavedCredentialsStrict()).isNotNull();

      front.address = _Address.isHttp;
      check((await api.getCurrentUser()).id).equals('user-a');
      check(front.renewals).equals(1);
    });
  }
}

/// What stands in front of [server] at http.
final class _Front implements HttpClientAdapter {
  _Front(this.server);

  final HttpClientAdapter server;
  var address = _Address.isHttp;

  /// The renewals sent here, and what was asked before one.
  int renewals = 0;
  final asked = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == _renewal) {
      options.method == 'POST' ? renewals++ : asked.add(options);
      switch (address) {
        case _Address.isHttp:
          break;
        case _Address.leadsToHttps:
          return ResponseBody.fromString(
            '',
            301,
            headers: {
              'location': ['${options.uri.replace(scheme: 'https')}'],
            },
          );
        case _Address.givesNoAnswer:
          throw DioException.connectionError(
            requestOptions: options,
            reason: 'refused',
          );
      }
    }
    return server.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) {}
}
