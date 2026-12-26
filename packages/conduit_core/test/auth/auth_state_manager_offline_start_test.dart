import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiDatabaseAccessProvider;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

/// An Open WebUI 0.14.2 session this app renews, started again after its
/// access token ran out while the app was closed: on fake time, over the
/// real storage with every box in memory, against a fake of the server's
/// session routes.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const email = 'a@example.test';
  const password = 'invented-password-a';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: password);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  /// Signed in, then the app closed for [closedFor] with the server out of
  /// reach (so nothing renewed it), then started again.
  Future<({SignOutProcess process, String began})> startedAfter(
    Duration closedFor, {
    required bool online,
    FutureOr<void> Function()? beforeStart,
  }) async {
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final first = await device.start(openWebUi: server);
    check(await first.auth.login(email, password, rememberCredentials: true))
        .isTrue();
    final began = first.current.token!;
    server.offline = true;
    await device.restart();
    await Future<void>.delayed(closedFor);
    server.offline = !online;
    await beforeStart?.call();
    final process = await device.start(openWebUi: server);
    // As the sidebar reads the server's settings, from the start on.
    process.container.listen(backendConfigProvider, (_, _) {});
    // Past the start's own check of the token, retries included.
    await Future<void>.delayed(const Duration(seconds: 30));
    return (process: process, began: began);
  }

  test('opened offline after its token ran out, the account is signed in '
      'with what it holds; once the server answers, its refusal renews the '
      'session and the request is sent again, with no sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: false,
      );

      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
      check(process.current.user?.id).equals('user-a');
      check((await device.secure.readAll())['auth_token_v2']).equals(began);
      check(server.refreshes).isEmpty();

      server.offline = false;
      final api = process.container.read(apiServiceProvider)!;
      check((await api.getCurrentUser()).id).equals('user-a');

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
      check((await device.secure.readAll())['auth_token_v2']).equals(renewed);
      check(server.refreshes).length.equals(1);
    });
  });

  test('opened offline after its token ran out, the account renews on its '
      'own once the server answers, with no request asking', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: false,
      );

      final settings = process.container.listen(
        backendConfigProvider,
        (_, _) {},
      );
      check(settings.read().value).isNull();

      server.offline = false;
      // Four fifths of the token's 15 minutes after it was kept, then
      // every 30 seconds while it stays.
      await Future<void>.delayed(const Duration(minutes: 13));
      check(settings.read().value?.enableCalendar).equals(true);

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  for (final cached in [true, false]) {
    test('started online after its token ran out, '
        '${cached ? 'its user cached' : 'with no cached user'}, the session '
        'is renewed without a sign-in', () {
      onFakeTime(() async {
        final (:process, :began) = await startedAfter(
          const Duration(minutes: 20),
          online: true,
          // Start-up then holds loading while it checks the token.
          beforeStart: cached ? null : () => device.storage.saveLocalUser(null),
        );

        final token = process.current.token!;
        check(token).not((it) => it.equals(began));
        check(sameOpenWebUiSession(token, began)).isTrue();
        check(process.current.status).equals(AuthStatus.authenticated);
        check(process.current.user?.id).equals('user-a');
        // What the server tells only an account is read with the renewal.
        final settings = process.container.read(backendConfigProvider).value;
        check(settings?.enableCalendar).equals(true);
        check(server.refreshes).length.equals(1);
      });
    });
  }

  test('a refresh shows what changed after an earlier read began, and that '
      'read does not put the old state back when it ends', () {
    onFakeTime(() async {
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 1),
        online: true,
      );
      bool? calendar() =>
          process.container.read(backendConfigProvider).value?.enableCalendar;
      final settings = process.container.read(backendConfigProvider.notifier);
      check(calendar()).equals(true);

      final voices = server.holdVoices = Completer<void>();
      final earlier = settings.refresh();
      await Future<void>.delayed(const Duration(seconds: 1));
      server
        ..holdVoices = null
        ..calendar = false;
      final later = settings.refresh();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(calendar()).equals(false);

      voices.complete();
      await (earlier, later).wait;
      check(calendar()).equals(false);
    });
  });

  test('a config checked while the first read is under way is not put back by '
      'that read', () {
    onFakeTime(() async {
      final voices = Completer<void>();
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 1),
        online: true,
        beforeStart: () => server.holdVoices = voices,
      );
      server
        ..holdVoices = null
        ..calendar = false;
      final settings = process.container.read(backendConfigProvider.notifier);
      await settings.cacheForServer(
        const BackendConfig(version: '0.14.2', enableCalendar: false),
        account.id,
      );
      final joined = settings.refresh(firstWillDo: true);
      await Future<void>.delayed(const Duration(seconds: 1));
      voices.complete();
      await joined;
      await Future<void>.delayed(const Duration(seconds: 1));
      check(process.container.read(backendConfigProvider).value?.enableCalendar)
          .equals(false);
    });
  });

  test('a config checked while an earlier read ends is the one saved', () {
    onFakeTime(() async {
      final voices = Completer<void>();
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 1),
        online: true,
        beforeStart: () => server.holdVoices = voices,
      );
      final saved = device.holdTransportSave = Completer<void>();
      final checked = process.container
          .read(backendConfigProvider.notifier)
          .cacheForServer(
            const BackendConfig(version: '0.14.2', enableCalendar: false),
            account.id,
          );
      await Future<void>.delayed(const Duration(seconds: 1));
      voices.complete();
      await Future<void>.delayed(const Duration(seconds: 1));
      saved.complete();
      await checked;
      await Future<void>.delayed(const Duration(seconds: 1));

      final kept = await device.storage.getLocalBackendConfig();
      check(kept?.enableCalendar).equals(false);
      check(process.container.read(backendConfigProvider).value?.enableCalendar)
          .equals(false);
    });
  });

  test('a read that another caller shares is still shown and saved', () {
    onFakeTime(() async {
      final voices = Completer<void>();
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 1),
        online: true,
        beforeStart: () => server.holdVoices = voices,
      );
      final container = process.container;
      final asked = container
          .read(backendConfigProvider.notifier)
          .answerFor(container.read(apiServiceProvider)!);
      await Future<void>.delayed(const Duration(seconds: 1));
      voices.complete();

      check((await asked)?.enableCalendar).equals(true);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(container.read(backendConfigProvider).value?.enableCalendar)
          .equals(true);
      final kept = await device.storage.getLocalBackendConfig();
      check(kept?.enableCalendar).equals(true);
    });
  });

  /// A read held at the voices that [whileHeld] is told of the answer to,
  /// then let go.
  Future<void> heldRead(
    Future<void> Function(
      ProviderContainer container,
      Future<BackendConfig?> asked,
      void Function() release,
    )
    whileHeld,
  ) async {
    final voices = Completer<void>();
    server.websocketOnly = true;
    final (:process, began: _) = await startedAfter(
      const Duration(minutes: 1),
      online: true,
      beforeStart: () => server.holdVoices = voices,
    );
    final container = process.container;
    final asked = container
        .read(backendConfigProvider.notifier)
        .answerFor(container.read(apiServiceProvider)!);
    await whileHeld(container, asked, voices.complete);
  }

  const checkedLater = BackendConfig(
    version: '0.14.2',
    enableCalendar: false,
    enableWebsocket: false,
  );

  test('who asked is told the newer answer, once one is shown', () {
    onFakeTime(
      () => heldRead((container, asked, release) async {
        await container
            .read(backendConfigProvider.notifier)
            .cacheForServer(checkedLater, account.id);
        release();
        check((await asked)?.enableCalendar).equals(false);
      }),
    );
  });

  test('who asked is told nothing once the account is signed out', () {
    onFakeTime(
      () => heldRead((container, asked, release) async {
        await container.read(authStateManagerProvider.notifier).logout();
        release();
        check(await asked).isNull();
      }),
    );
  });

  test('an answer older than the one shown does not set the transport', () {
    onFakeTime(
      () => heldRead((container, asked, release) async {
        await container
            .read(backendConfigProvider.notifier)
            .cacheForServer(checkedLater, account.id);
        release();
        await asked;
        await Future<void>.delayed(const Duration(seconds: 1));
        check(container.read(appSettingsProvider).socketTransportMode)
            .equals('polling');
      }),
    );
  });

  test('who asked does not wait for the answer to be saved', () {
    onFakeTime(
      () => heldRead((container, asked, release) async {
        final saved = device.holdTransportSave = Completer<void>();
        release();
        final answer = await asked.timeout(const Duration(seconds: 1));
        check(answer?.enableCalendar).equals(true);
        // The save has begun, and is held.
        await Future<void>.delayed(const Duration(seconds: 1));
        check(device.holdTransportSave).isNull();
        check(container.read(backendConfigProvider).value).isNull();
        saved.complete();
      }),
    );
  });

  test('a check made before the sign-in changes nothing once the session has '
      'its own answer', () {
    onFakeTime(() async {
      server.websocketOnly = true;
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 1),
        online: true,
      );
      final container = process.container;
      await container
          .read(backendConfigProvider.notifier)
          .cacheForServer(checkedLater, account.id);
      await Future<void>.delayed(const Duration(seconds: 1));

      check(container.read(backendConfigProvider).value?.enableCalendar)
          .equals(true);
      check(container.read(appSettingsProvider).socketTransportMode)
          .equals('ws');
    });
  });

  test('an answer nobody took does not stand before a read begun after it', () {
    onFakeTime(() async {
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 1),
        online: true,
      );
      final container = process.container;
      final settings = container.read(backendConfigProvider.notifier);
      Future<void> refreshHeldAt(
        Completer<void> voices,
        Future<void> Function() meanwhile,
      ) async {
        server.holdVoices = voices;
        final read = settings.refresh();
        await Future<void>.delayed(const Duration(seconds: 1));
        await meanwhile();
        server.holdVoices = null;
        voices.complete();
        await read;
        await Future<void>.delayed(const Duration(seconds: 1));
      }

      // Another server is in use as the answer comes: it has no owner.
      await refreshHeldAt(
        Completer<void>(),
        () => PreferencesStore.put(PreferenceKeys.activeServerId, 'b'),
      );
      await PreferencesStore.put(
        PreferenceKeys.activeServerId,
        account.id,
      );
      server.calendar = false;
      await refreshHeldAt(Completer<void>(), () async {
        // The settings are built again while the newer read is out.
        container.read(openWebUiDatabaseAccessProvider.notifier).close();
        await Future<void>.delayed(const Duration(seconds: 1));
      });
      check(container.read(backendConfigProvider).value?.enableCalendar)
          .equals(false);
    });
  });

  test('settings read as anybody are read again when another read of them '
      'renews the session', () {
    onFakeTime(() async {
      final (:process, began: _) = await startedAfter(
        const Duration(minutes: 20),
        online: true,
        beforeStart: () => server.refreshOffline = true,
      );
      final settings = process.container.listen(
        backendConfigProvider,
        (_, _) {},
      );
      check(settings.read().value).isNotNull();
      check(settings.read().value?.enableCalendar).isNull();

      server.refreshOffline = false;
      final other = await process.container
          .read(apiServiceProvider)!
          .getBackendConfig(withAudio: false);
      check(other?.enableCalendar).equals(true);
      check(server.refreshes).length.equals(1);
      await Future<void>.delayed(const Duration(seconds: 5));
      check(settings.read().value?.enableCalendar).equals(true);
    });
  });

  test('a server that tells an account no more than anybody is read twice and '
      'renews once, however long the app is open; a new sign-in asks anew', () {
    onFakeTime(() async {
      server
        ..namesAccountSettings = false
        ..configAnswersLeft = 50;
      int reads() => server.requests.where((r) => r == 'GET /api/config').length;
      late int before;
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: true,
        beforeStart: () => before = reads(),
      );
      check(reads() - before).isLessOrEqual(2);
      check(server.refreshes).length.equals(1);
      check(process.current.token).not((it) => it.equals(began));

      before = reads();
      await Future<void>.delayed(const Duration(minutes: 35));
      // The session's own renewals go on, and are followed by no read.
      check(server.refreshes.length).isGreaterThan(2);
      check(server.refreshes.length).isLessThan(6);
      check(reads()).equals(before);
      check(process.current.status).equals(AuthStatus.authenticated);

      server.namesAccountSettings = true;
      check(await process.auth.login(email, password, rememberCredentials: true))
          .isTrue();
      await Future<void>.delayed(const Duration(minutes: 1));
      final settings = process.container.read(backendConfigProvider).value;
      check(settings?.enableCalendar).equals(true);
    });
  });

  test('started while the server refuses the token and its refresh cannot '
      'get through: the account stays open with what it holds, and renews '
      'by itself once the network lets it, with no sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: true,
        beforeStart: () => server.refreshOffline = true,
      );

      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
      check(process.current.user?.id).equals('user-a');
      check((await device.secure.readAll())['auth_token_v2']).equals(began);
      check(server.refreshes).isEmpty();
      final settings = process.container.listen(
        backendConfigProvider,
        (_, _) {},
      );
      check(settings.read().value?.enableCalendar).isNull();

      server.refreshOffline = false;
      await Future<void>.delayed(const Duration(minutes: 13));

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.user?.id).equals('user-a');
      check(settings.read().value?.enableCalendar).equals(true);
    });
  });

  test('refused while open and its refresh cannot get through: the account '
      'stays open, and renews by itself once the network lets it', () {
    onFakeTime(() async {
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      final process = await device.start(openWebUi: server);
      check(
        await process.auth.login(email, password, rememberCredentials: true),
      ).isTrue();
      final began = process.current.token!;
      server
        ..expireAccessTokens()
        ..refreshOffline = true;

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();
      await Future<void>.delayed(const Duration(seconds: 30));
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);

      server.refreshOffline = false;
      await Future<void>.delayed(const Duration(minutes: 13));

      final renewed = process.current.token!;
      check(renewed).not((it) => it.equals(began));
      check(sameOpenWebUiSession(renewed, began)).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  test('started after its token ran out while its saved sign-in cannot be '
      'read: the token is kept, and the next start opens the account', () {
    onFakeTime(() async {
      final (:process, :began) = await startedAfter(
        const Duration(minutes: 20),
        online: false,
        beforeStart: () => device.secure.unreadableKey = 'user_credentials_v2',
      );

      check(process.current.status)
          .not((it) => it.equals(AuthStatus.unauthenticated));
      check((await device.secure.readAll())['auth_token_v2']).equals(began);

      device.secure.unreadableKey = null;
      await process.auth.refresh();
      await Future<void>.delayed(const Duration(seconds: 30));
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
    });
  });

  test('started with a token from before sessions that ran out, while its '
      'saved sign-in cannot be read: the token is kept, and nothing decided',
      () {
    onFakeTime(() async {
      final expired = legacyToken(user: 'user-a', exp: 1);
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      await device.storage.saveAuthToken(expired);
      await device.storage.saveCredentials(
        serverId: account.id,
        username: email,
        password: password,
      );
      device.secure.unreadableKey = 'user_credentials_v2';

      final process = await device.start(openWebUi: server);

      check(process.current.status)
          .not((it) => it.equals(AuthStatus.unauthenticated));
      check((await device.secure.readAll())['auth_token_v2']).equals(expired);
    });
  });

  test('revoked while the app was closed, the session signs out at start '
      'with the reason, and keeps nothing', () {
    onFakeTime(() async {
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      final first = await device.start(openWebUi: server);
      check(await first.auth.login(email, password, rememberCredentials: true))
          .isTrue();
      server.revoke(jwtClaims(first.current.token!)!['sid'] as String);
      await device.restart();
      await Future<void>.delayed(const Duration(minutes: 20));
      final process = await device.start(openWebUi: server);
      await Future<void>.delayed(const Duration(seconds: 30));

      check(process.current.status).equals(AuthStatus.credentialError);
      check(classifySignInFailure(process.current.error ?? ''))
          .equals(SignInFailure.openWebUiSessionEnded);
      check(process.current.token).isNull();
      final stored = await device.secure.readAll();
      check(stored['auth_token_v2']).isNull();
      check(stored['user_credentials_v2']).isNull();
    });
  });
}
