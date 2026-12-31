import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, withChatStorageProvenance;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// A token of a server before Open WebUI 0.14.2 that ran out while the app
/// was closed. A moment without a user closes the account's database and the
/// open chat, so a saved password signs in again without one.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const email = 'a@example.test';
  const password = 'invented-password-a';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = FakeOpenWebUiSessions(version: '0.14.1')
      ..users[email] = (id: 'user-a', password: password);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  /// Started again with a token that ran out, shown signed in while its check
  /// is held; [seen] gets every state from then on.
  Future<({SignOutProcess process, String expired, List<AuthState> seen})>
  startedExpired({bool remembered = true}) async {
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final first = await device.start(openWebUi: server);
    check(
      await first.auth.login(email, password, rememberCredentials: remembered),
    ).isTrue();
    final expired = first.current.token!;
    await Future<void>.delayed(const Duration(seconds: 1));
    await device.restart();
    server
      ..expireAccessTokens()
      ..holdUserChecks = Completer<void>()
      ..userCheckAsked = Completer<void>();
    final process = await device.start(openWebUi: server);
    check(process.current)
      ..has((it) => it.status, 'status').equals(AuthStatus.authenticated)
      ..has((it) => it.user?.id, 'user').equals('user-a');
    await server.userCheckAsked.future;
    final seen = <AuthState>[];
    process.container.listen<AsyncValue<AuthState>>(authStateManagerProvider, (
      _,
      next,
    ) {
      if (next.value case final state?) seen.add(state);
    });
    return (process: process, expired: expired, seen: seen);
  }

  void neverWithoutUser(List<AuthState> seen) => check(seen).every(
    (it) => it
      ..has((it) => it.user?.id, 'user').equals('user-a')
      ..has((it) => it.token, 'token').isNotNull(),
  );

  test('the saved password signs in again, and the person stays', () {
    onFakeTime(() async {
      final (:process, :expired, :seen) = await startedExpired();

      server.holdUserChecks!.complete();
      server.holdUserChecks = null;
      await Future<void>.delayed(const Duration(seconds: 20));

      check(process.current)
        ..has((it) => it.status, 'status').equals(AuthStatus.authenticated)
        ..has((it) => it.token, 'token').not((it) => it.equals(expired));
      check(seen).isNotEmpty();
      neverWithoutUser(seen);
    });
  });

  test("so does the connection issue's Retry", () {
    onFakeTime(() async {
      final (:process, :expired, :seen) = await startedExpired();
      process.auth.onAuthIssue(AuthFailureKind.proxyPage);
      check(process.current.status).equals(AuthStatus.error);

      final retried = process.auth.retryConnectionIssue();
      server.holdUserChecks!.complete();
      server.holdUserChecks = null;
      await retried;
      await Future<void>.delayed(const Duration(seconds: 20));

      check(process.current)
        ..has((it) => it.status, 'status').equals(AuthStatus.authenticated)
        ..has((it) => it.token, 'token').not((it) => it.equals(expired));
      neverWithoutUser(seen);
    });
  });

  for (final (what, remembered) in [
    ('a saved password that is no longer right', true),
    ('no saved password', false),
  ]) {
    test('$what signs out', () {
      onFakeTime(() async {
        final (:process, expired: _, seen: _) = await startedExpired(
          remembered: remembered,
        );
        server.users[email] = (id: 'user-a', password: 'another');

        server.holdUserChecks!.complete();
        server.holdUserChecks = null;
        await Future<void>.delayed(const Duration(seconds: 20));

        check(process.current)
          ..has((it) => it.isAuthenticated, 'signed in').isFalse()
          ..has((it) => it.token, 'token').isNull()
          ..has((it) => it.user, 'user').isNull();
        check(await device.storage.getAuthToken()).isNull();
        check(await device.storage.getLocalUser()).isNull();
      });
    });
  }

  for (final (what, remembered, tokenStays) in [
    ('a saved password that is no longer right', true, false),
    ('no saved password', false, false),
    ('a token that the key store does not delete', false, true),
  ]) {
    test('refused in use, $what leaves no user behind', () {
      onFakeTime(() async {
        await device.storage.saveServerConfigs([account]);
        await device.storage.setActiveServerId(account.id);
        final process = await device.start(openWebUi: server);
        check(
          await process.auth.login(
            email,
            password,
            rememberCredentials: remembered,
          ),
        ).isTrue();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(await device.storage.getLocalUser()).isNotNull();
        await device.storage.saveLocalModels(const [
          Model(id: 'lantern', name: 'Lantern'),
        ]);
        if (tokenStays) device.secure.alwaysRefusedDeleteKey = 'auth_token_v2';

        server
          ..users[email] = (id: 'user-a', password: 'another')
          ..expireAccessTokens();
        process.auth.onAuthIssue(AuthFailureKind.sessionRejected);
        await Future<void>.delayed(const Duration(seconds: 20));

        check(process.current)
          ..has((it) => it.status, 'status').equals(AuthStatus.credentialError)
          ..has((it) => it.token, 'token').isNull()
          ..has((it) => it.user, 'user').isNull();
        check(await device.storage.getLocalUser()).isNull();
        check(await device.storage.getLocalModels()).isEmpty();
      });
    });
  }

  // As somebody asks for it from a push account whose server refused it.
  for (final (what, password, id, offline, works, person) in [
    ('the saved password renews', 'invented-password-a', 'user-a', false, true, 'user-a'),
    ('no answer from the server keeps', 'invented-password-a', 'user-a', true, false, 'user-a'),
    ('a saved password that is no longer right ends', 'another', 'user-a', false, false, null),
    ('no saved password ends', null, 'user-a', false, false, null),
    ('another person with that password ends', 'invented-password-a', 'user-b', false, false, 'user-b'),
  ]) {
    final stays = person == 'user-a';
    test('a session found refused in use: $what it'
        '${stays ? ', and at no moment is nobody signed in' : ''}', () {
      onFakeTime(() async {
        await device.storage.saveServerConfigs([account]);
        await device.storage.setActiveServerId(account.id);
        final process = await device.start(openWebUi: server);
        check(
          await process.auth.login(
            email,
            'invented-password-a',
            rememberCredentials: password != null,
          ),
        ).isTrue();
        await Future<void>.delayed(const Duration(seconds: 1));
        final container = process.container
          ..listen(activeConversationProvider, (_, _) {});
        final chat = withChatStorageProvenance(
          Conversation(
            id: 'garden',
            title: 'Garden plan',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            messages: const [],
          ),
          ChatStorageKind.openWebUi,
        );
        container.read(activeConversationProvider.notifier).set(chat);
        await Future<void>.delayed(const Duration(seconds: 1));
        check(container.read(activeConversationProvider)?.id).equals('garden');

        server
          ..users[email] = (id: id, password: password ?? 'another')
          ..expireAccessTokens()
          ..offline = offline;
        final refused = process.current.token!;
        final seen = <AuthState>[];
        container.listen<AsyncValue<AuthState>>(authStateManagerProvider, (
          _,
          next,
        ) {
          if (next.value case final state?) seen.add(state);
        });
        check(await process.auth.answerRefusedSession(refused)).equals(works);
        await Future<void>.delayed(const Duration(seconds: 20));

        check(process.current)
          ..has((it) => it.user?.id, 'user').equals(person)
          ..has((it) => it.token == refused, 'token stays').equals(offline);
        if (stays) neverWithoutUser(seen);
        if (offline) {
          check(process.current.status).equals(AuthStatus.error);
          check(process.current.hasValidToken).isTrue();
        }
        if (person != null) {
          check(
            container.read(activeConversationProvider)?.id,
          ).equals(stays ? 'garden' : null);
        }
      });
    });
  }
}
