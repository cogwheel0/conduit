import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// What a save of the profile wrote belongs to the sign-in it was made in, and a copy
/// of the user read or asked for before it doesn't replace it.
void main() {
  const email = 'a@example.test';
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const old = 'data:image/png;base64,T0xE';
  const saved = 'data:image/png;base64,TkVX';
  const later = 'data:image/png;base64,TEFURVI=';

  late SignOutDevice device;
  late _Server server;
  late SignOutProcess process;
  late String userId;
  late List<String?> photos;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = _Server(old);
    server.sessions
      ..version = '0.14.1'
      ..users[email] = (id: 'user-a', password: 'invented-a');
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    process = await device.start(openWebUi: server);
    check(await process.auth.login(email, 'invented-a')).isTrue();
    await pumpEventQueue();
    userId = process.current.user!.id;
    photos = [];
    process.container.listen(authStateManagerProvider, (_, next) {
      if (next.value?.user case final user?) photos.add(user.profileImage);
    });
  });

  tearDown(() async {
    server.letGo();
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<void> save(Object signIn) => process.auth.profileSaved(
    userId,
    signIn: signIn,
    name: 'A',
    photo: saved,
  );

  Future<String?> cached() async =>
      (await process.container
              .read(optimizedStorageServiceProvider)
              .getLocalUserWithAvatar())
          ?.profileImage;

  test(
    'a save that ends while the sign-in is refreshed is shown by it',
    () async {
      check(process.current.user!.profileImage).equals(old);
      server.holds = true;
      final refreshed = process.auth.refresh();
      check(process.current.isLoading).isTrue();
      photos.clear();
      await save(process.auth.signInNow);
      await refreshed;
      await pumpEventQueue();
      check(process.current.isAuthenticated).isTrue();
      check(photos.toSet()).deepEquals({saved});
      check(await cached()).equals(saved);
    },
  );

  test('the server\'s word on the user counts where it was asked for after the '
      'save, and not before', () async {
    server.holds = true;
    await process.auth.refresh();
    await pumpEventQueue();
    check(server.asked).equals(1);
    photos.clear();
    final saving = save(process.auth.signInNow);
    server.letGo();
    await saving;
    await pumpEventQueue();
    check(photos.toSet()).deepEquals({saved});
    check(await cached()).equals(saved);

    // Changed once more, elsewhere.
    server.photo = later;
    await process.auth.refresh();
    await pumpEventQueue();
    check(process.current.user!.profileImage).equals(later);
    photos.clear();
    await process.auth.refresh();
    await pumpEventQueue();
    check(photos.toSet()).deepEquals({later});
  });

  for (final (name, ends) in [
    ('ends while the renewed one is checked', false),
    ('began before it and ends after', true),
  ]) {
    test('a save that $name is shown over a renewal of the session', () async {
      server.sessions.version = '0.14.2';
      check(
        await process.auth.login(
          email,
          'invented-a',
          rememberCredentials: true,
        ),
      ).isTrue();
      await pumpEventQueue();
      photos.clear();
      final signIn = process.auth.signInNow;
      final token = process.current.token!;
      server.holds = true;
      final renewed = process.auth.renewOpenWebUiSession(token);
      await pumpEventQueue();
      check(server.asked).equals(1);
      if (!ends) await save(signIn);
      server.letGo();
      check(await renewed).isNotNull().not((it) => it.equals(token));
      if (ends) await save(signIn);
      await pumpEventQueue();
      check(process.current.user!.profileImage).equals(saved);
      if (!ends) check(photos.toSet()).deepEquals({saved});
      check(await cached()).equals(saved);
    });
  }

  test('a save made in an earlier sign-in of the same person changes nothing, '
      'though the token is the same', () async {
    final signIn = process.auth.signInNow;
    final token = process.current.token!;
    check(await process.auth.loginWithApiKey(token)).isTrue();
    await pumpEventQueue();
    check(process.current.token).equals(token);
    await save(signIn);
    await pumpEventQueue();
    check(process.current.user!.profileImage).equals(old);
    check(await cached()).equals(old);
  });
}

/// Answers a check of the sign-in with the user's photo as it was when asked.
final class _Server implements HttpClientAdapter {
  _Server(this.photo);

  final sessions = FakeOpenWebUiSessions();
  String photo;

  /// Keeps those answers back, until [letGo].
  bool holds = false;
  int asked = 0;
  var _gate = Completer<void>();

  void letGo() {
    holds = false;
    _gate.complete();
    _gate = Completer<void>();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final answer = await sessions.fetch(options, requestStream, cancelFuture);
    if (options.method != 'GET' || options.uri.path != '/api/v1/auths/') {
      return answer;
    }
    final bytes = await answer.stream.expand((chunk) => chunk).toList();
    final body = {
      ...jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
      'profile_image_url': photo,
    };
    if (holds) {
      asked++;
      await _gate.future;
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      answer.statusCode,
      headers: answer.headers,
    );
  }

  @override
  void close({bool force = false}) => sessions.close(force: force);
}
