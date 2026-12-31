import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';

import '../../support/fake_time.dart';

void main() {
  const previousConfig = ServerConfig(
    id: 'previous',
    name: 'Previous',
    url: 'https://previous.example',
    isActive: true,
  );
  const candidate = ServerConfig(
    id: 'candidate',
    name: 'Candidate',
    url: 'https://candidate.example',
    isActive: true,
  );
  const user = User(
    id: 'user',
    username: 'user',
    email: 'user@example.test',
    role: 'user',
  );
  const token = 'validated-proxy-token';

  setUpAll(() {
    registerFallbackValue(<ServerConfig>[]);
    registerFallbackValue(candidate);
    registerFallbackValue((
      revision: 0,
      serverConfig: previousConfig,
      requireActive: true,
    ));
    registerFallbackValue(<String, String>{});
    registerFallbackValue(() => true);
    registerFallbackValue(() {});
  });

  test('a newer server selection fences the older publication', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    final firstEntered = Completer<void>();
    final releaseFirst = Completer<void>();
    final publishedServerIds = <String>[];
    when(
      () => storage.selectUnauthenticatedServerConfig(
        any(),
        publish: any(named: 'publish'),
        canCommit: any(named: 'canCommit'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
        joins: any(named: 'joins'),
        onWriting: any(named: 'onWriting'),
      ),
    ).thenAnswer((invocation) async {
      final config = invocation.positionalArguments.single as ServerConfig;
      final canCommit =
          invocation.namedArguments[#canCommit] as bool Function();
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      if (config.id == previousConfig.id) {
        firstEntered.complete();
        await releaseFirst.future;
      }
      if (!canCommit()) return false;
      // As storage does: its first write is announced before publication.
      (invocation.namedArguments[#onWriting] as void Function()?)?.call();
      await publish();
      publishedServerIds.add(config.id);
      return true;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);

    final olderSelection = notifier.selectUnauthenticatedServerConfig(
      previousConfig,
    );
    await firstEntered.future;
    await notifier.selectUnauthenticatedServerConfig(candidate);
    releaseFirst.complete();
    await olderSelection;

    check(publishedServerIds).deepEquals([candidate.id]);
    check(container.read(authStateManagerProvider).requireValue.status)
        .equals(AuthStatus.unauthenticated);
  });

  test('a rolled-back login publication restores in-memory auth', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      throw StateError('durable publication rollback');
    });
    final api = _SuccessfulAuthApi();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);

    await check(
      container
          .read(authStateManagerProvider.notifier)
          .login('user', 'password'),
    ).throws<Exception>();

    final auth = container.read(authStateManagerProvider).requireValue;
    check(auth.status).equals(AuthStatus.unauthenticated);
    check(auth.token).isNull();
    check(auth.user).isNull();
    check(auth.isLoading).isFalse();
    check(api.authToken).isNull();
  });

  test(
    'login keeps the replacement API authenticated when clearing logout fence',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);

      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(
        () =>
            storage.saveLocalUserWithAvatar(user, avatarUrl: user.profileImage),
      ).thenAnswer((_) async {});
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final canCommit =
            invocation.namedArguments[#canCommit] as bool Function();
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        if (!canCommit()) return false;
        await publish();
        return canCommit();
      });

      final createdApis = <_SuccessfulAuthApi>[];
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWith((ref) {
            ref.watch(incompleteLogoutFenceProvider);
            final api = _SuccessfulAuthApi();
            createdApis.add(api);
            ref.onDispose(api.dispose);
            return api;
          }),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);

      check(
        await container
            .read(incompleteLogoutFenceProvider.notifier)
            .mark(),
      ).isTrue();
      final preLoginApi = container.read(apiServiceProvider);
      check(preLoginApi).isNotNull();

      check(
        await container
            .read(authStateManagerProvider.notifier)
            .login('user', 'password'),
      ).isTrue();

      final activeApi = container.read(apiServiceProvider);
      check(activeApi).isNotNull();
      check(activeApi!.authToken).equals(token);
      check(identical(activeApi, preLoginApi)).isFalse();
      check(createdApis.length >= 3).isTrue();
    },
  );

  test(
    'prevalidated proxy persistence failure restores config and session',
    () async {
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
        (_) async => (
          configs: const [previousConfig],
          activeServerId: previousConfig.id,
          transactionId: 7,
        ),
      );
      when(
        () => storage.commitServerConfigCandidateSession(
          candidate: candidate,
          transactionId: 7,
          token: token,
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenThrow(StateError('keychain'));
      when(
        () => storage.discardServerConfigCandidate(
          candidate: any(named: 'candidate'),
          transactionId: any(named: 'transactionId'),
        ),
      ).thenAnswer((_) async => true);

      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);

      await expectLater(
        container
            .read(authStateManagerProvider.notifier)
            .commitPrevalidatedProxySession(
              serverConfig: candidate,
              token: token,
              user: user,
            ),
        throwsA(isA<Exception>()),
      );

      final auth = container.read(authStateManagerProvider).requireValue;
      check(auth.status).equals(AuthStatus.unauthenticated);
      check(auth.token).isNull();
      check(auth.user).isNull();
      verify(
        () => storage.discardServerConfigCandidate(
          candidate: candidate,
          transactionId: 7,
        ),
      ).called(1);
    },
  );

  test('prevalidated proxy publishes only after token persistence', () async {
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: 11,
      ),
    );
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: candidate,
        transactionId: 11,
        token: token,
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final canCommit =
          invocation.namedArguments[#canCommit] as bool Function();
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      if (!canCommit()) return false;
      await publish();
      return true;
    });

    var defaultModelReads = 0;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        defaultModelProvider.overrideWith((ref) async {
          defaultModelReads += 1;
          return null;
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);

    final committed = await container
        .read(authStateManagerProvider.notifier)
        .commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: token,
          user: user,
        );

    check(committed).isTrue();
    final auth = container.read(authStateManagerProvider).requireValue;
    check(auth.status).equals(AuthStatus.authenticated);
    check(auth.token).equals(token);
    check(auth.user).equals(user);
    await Future<void>.delayed(Duration.zero);
    check(defaultModelReads).equals(0);
    verify(
      () => storage.commitServerConfigCandidateSession(
        candidate: candidate,
        transactionId: 11,
        token: token,
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).called(1);
    verifyNever(
      () => storage.discardServerConfigCandidate(
        candidate: any(named: 'candidate'),
        transactionId: any(named: 'transactionId'),
      ),
    );
  });

  test('authenticated publication replaced synchronously cannot cache a stale user', () async {
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: 13,
      ),
    );
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: candidate,
        transactionId: 13,
        token: token,
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);

    var replaced = false;
    final subscription = container.listen(authStateManagerProvider, (
      previous,
      next,
    ) {
      if (replaced || next.asData?.value.isAuthenticated != true) return;
      replaced = true;
      container.read(authStateManagerProvider.notifier).onAuthIssue();
    });
    addTearDown(subscription.close);

    check(
      await container
          .read(authStateManagerProvider.notifier)
          .commitPrevalidatedProxySession(
            serverConfig: candidate,
            token: token,
            user: user,
          ),
    ).isTrue();
    await Future<void>.delayed(Duration.zero);

    check(replaced).isTrue();
    check(container.read(authStateManagerProvider).requireValue.status)
        .equals(AuthStatus.error);
    verifyNever(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null));
  });

  test('overlapping failures restore the last settled auth state', () async {
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    var stageCall = 0;
    when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: ++stageCall,
      ),
    );
    when(
      () => storage.discardServerConfigCandidate(
        candidate: any(named: 'candidate'),
        transactionId: any(named: 'transactionId'),
      ),
    ).thenAnswer((_) async => true);
    final firstCommitEntered = Completer<void>();
    final releaseFirstCommit = Completer<void>();
    var commitCall = 0;
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: candidate,
        transactionId: any(named: 'transactionId'),
        token: token,
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((_) async {
      commitCall++;
      if (commitCall == 1) {
        firstCommitEntered.complete();
        await releaseFirstCommit.future;
        return false;
      }
      throw StateError('second persistence failed');
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);

    final first = notifier.commitPrevalidatedProxySession(
      serverConfig: candidate,
      token: token,
      user: user,
    );
    await firstCommitEntered.future;
    await expectLater(
      notifier.commitPrevalidatedProxySession(
        serverConfig: candidate,
        token: token,
        user: user,
      ),
      throwsA(isA<Exception>()),
    );

    final afterSecond = container.read(authStateManagerProvider).requireValue;
    check(afterSecond.status).equals(AuthStatus.unauthenticated);
    check(afterSecond.isLoading).isFalse();
    releaseFirstCommit.complete();
    check(await first).isFalse();
    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.unauthenticated);
    check(settled.isLoading).isFalse();
  });

  test(
    'incomplete proxy rollback never republishes the previous token',
    () async {
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      var stageCall = 17;
      when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
        (_) async => (
          configs: const [previousConfig],
          activeServerId: previousConfig.id,
          transactionId: ++stageCall,
        ),
      );
      var commitCall = 0;
      when(
        () => storage.commitServerConfigCandidateSession(
          candidate: candidate,
          transactionId: any(named: 'transactionId'),
          token: token,
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        if (++commitCall == 1) {
          final publish =
              invocation.namedArguments[#publish] as FutureOr<void> Function();
          await publish();
          return true;
        }
        throw const ServerConfigSessionRollbackException(
          commitError: 'candidate write failed',
          rollbackError: 'baseline restore failed',
        );
      });
      late ProviderContainer container;
      var tokenWasClearedBeforeConfigInvalidation = false;
      when(
        () => storage.discardServerConfigCandidate(
          candidate: candidate,
          transactionId: 19,
        ),
      ).thenAnswer((_) async {
        tokenWasClearedBeforeConfigInvalidation =
            container.read(authStateManagerProvider).requireValue.token == null;
        return false;
      });

      container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);

      final notifier = container.read(authStateManagerProvider.notifier);
      check(
        await notifier.commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: token,
          user: user,
        ),
      ).isTrue();
      check(container.read(authStateManagerProvider).requireValue.status)
          .equals(AuthStatus.authenticated);

      await expectLater(
        notifier.commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: token,
          user: user,
        ),
        throwsA(isA<Exception>()),
      );

      final auth = container.read(authStateManagerProvider).requireValue;
      check(auth.status).equals(AuthStatus.unauthenticated);
      check(auth.token).isNull();
      check(auth.user).isNull();
      check(auth.isLoading).isFalse();
      check(tokenWasClearedBeforeConfigInvalidation).isTrue();
    },
  );

  test(
    'superseded rollback uncertainty poisons a newer failing attempt',
    () async {
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      var stageCall = 29;
      when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
        (_) async => (
          configs: const [previousConfig],
          activeServerId: previousConfig.id,
          transactionId: ++stageCall,
        ),
      );
      when(
        () => storage.discardServerConfigCandidate(
          candidate: candidate,
          transactionId: any(named: 'transactionId'),
        ),
      ).thenAnswer((_) async => false);

      final olderCommitEntered = Completer<void>();
      final newerCommitEntered = Completer<void>();
      final releaseOlderCommit = Completer<void>();
      final releaseNewerCommit = Completer<void>();
      var commitCall = 0;
      when(
        () => storage.commitServerConfigCandidateSession(
          candidate: candidate,
          transactionId: any(named: 'transactionId'),
          token: token,
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        switch (++commitCall) {
          case 1:
            final publish =
                invocation.namedArguments[#publish]
                    as FutureOr<void> Function();
            await publish();
            return true;
          case 2:
            olderCommitEntered.complete();
            await releaseOlderCommit.future;
            throw const ServerConfigSessionRollbackException(
              commitError: 'superseded candidate write failed',
              rollbackError: 'superseded baseline restore failed',
            );
          default:
            newerCommitEntered.complete();
            await releaseNewerCommit.future;
            throw StateError('newer persistence failed');
        }
      });

      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      check(
        await notifier.commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: token,
          user: user,
        ),
      ).isTrue();

      final older = notifier.commitPrevalidatedProxySession(
        serverConfig: candidate,
        token: token,
        user: user,
      );
      await olderCommitEntered.future;
      final newer = notifier.commitPrevalidatedProxySession(
        serverConfig: candidate,
        token: token,
        user: user,
      );
      await newerCommitEntered.future;

      releaseOlderCommit.complete();
      await expectLater(older, throwsA(isA<Exception>()));
      final poisonedLoading = container
          .read(authStateManagerProvider)
          .requireValue;
      check(poisonedLoading.status).equals(AuthStatus.loading);
      check(poisonedLoading.token).isNull();
      check(poisonedLoading.user).isNull();

      releaseNewerCommit.complete();
      await expectLater(newer, throwsA(isA<Exception>()));
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.unauthenticated);
      check(settled.token).isNull();
      check(settled.user).isNull();
      check(settled.isLoading).isFalse();
    },
  );

  test(
    'foreground ownership rejection settles tokenless for every auth mode',
    () async {
      for (final mode in _MixedAuthMode.values) {
        final storage = _Storage();
        when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
        when(() => storage.getSavedCredentialsStrict())
            .thenAnswer((_) async => null);
        when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
        when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
            .thenAnswer((_) async {});
        when(
          () => storage.captureServerSessionOwnership(
            validatedConfig: any(named: 'validatedConfig'),
            requireActive: true,
          ),
        ).thenAnswer(
          (_) async =>
              (revision: 1, serverConfig: previousConfig, requireActive: true),
        );
        when(
          () => storage.commitExistingServerSession(
            ownership: any(named: 'ownership'),
            token: any(named: 'token'),
            canCommit: any(named: 'canCommit'),
            publish: any(named: 'publish'),
            rememberedCredentials: any(named: 'rememberedCredentials'),
            onRollbackUncertain: any(named: 'onRollbackUncertain'),
          ),
        ).thenAnswer((_) async => false);

        final api = _SuccessfulAuthApi();
        final container = ProviderContainer(
          overrides: [
            optimizedStorageServiceProvider.overrideWithValue(storage),
            apiServiceProvider.overrideWithValue(api),
            defaultModelProvider.overrideWith((ref) async => null),
          ],
        );
        try {
          await container.read(authStateManagerProvider.future);
          await _waitForAuthStatus(container, AuthStatus.unauthenticated);
          final notifier = container.read(authStateManagerProvider.notifier);
          final committed = switch (mode) {
            _MixedAuthMode.password => notifier.login('user', 'password'),
            _MixedAuthMode.token => notifier.loginWithApiKey(token),
            _MixedAuthMode.ldap => notifier.ldapLogin('user', 'password'),
          };

          check(await committed).isFalse();
          final settled = container.read(authStateManagerProvider).requireValue;
          check(settled.status).equals(AuthStatus.unauthenticated);
          check(settled.token).isNull();
          check(settled.user).isNull();
          check(settled.isLoading).isFalse();
        } finally {
          container.dispose();
          api.dispose();
        }
      }
    },
  );

  test('logout supersedes a login before its first network request', () async {
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.clearAuthData()).thenAnswer((_) async {});
    _routeConditionalAuthClearToLegacyMock(storage);
    final captureEntered = Completer<void>();
    final releaseCapture = Completer<void>();
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer((_) async {
      captureEntered.complete();
      await releaseCapture.future;
      return (revision: 1, serverConfig: previousConfig, requireActive: true);
    });

    final api = _SuccessfulAuthApi();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);

    final login = notifier.login('user', 'password');
    await captureEntered.future;
    await notifier.logout();
    releaseCapture.complete();

    check(await login).isFalse();
    check(api.loginCalls).equals(0);
    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.unauthenticated);
    check(settled.token).isNull();
    check(settled.isLoading).isFalse();
  });

  test(
    'logout started by an auth publication listener wins the commit',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });

      final api = _SuccessfulAuthApi();
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      Future<void>? listenerLogout;
      var startedLogout = false;
      final subscription = container.listen<AsyncValue<AuthState>>(
        authStateManagerProvider,
        (previous, next) {
          final auth = next.asData?.value;
          if (!startedLogout && auth?.status == AuthStatus.authenticated) {
            startedLogout = true;
            listenerLogout = notifier.logout();
          }
        },
      );
      addTearDown(subscription.close);

      await expectLater(
        notifier.login('user', 'password'),
        throwsA(isA<Exception>()),
      );
      check(startedLogout).isTrue();
      await listenerLogout!;

      verify(() => storage.clearAuthData()).called(1);
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.unauthenticated);
      check(settled.token).isNull();
      check(settled.user).isNull();
      check(settled.isLoading).isFalse();
      check(api.authToken).isNull();
    },
  );

  test('newer login wins while remote logout is delayed', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(() => storage.clearAuthData()).thenAnswer((_) async {});
    _routeConditionalAuthClearToLegacyMock(storage);
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });
    final logoutEntered = Completer<void>();
    final releaseLogout = Completer<void>();
    final api = _SuccessfulAuthApi(
      logoutEntered: logoutEntered,
      releaseLogout: releaseLogout,
    );
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(await notifier.login('first-user', 'password')).isTrue();
    api.loginToken = 'rotated-session-token';

    final logout = notifier.logout();
    await logoutEntered.future;
    check(await notifier.login('user', 'password')).isTrue();
    releaseLogout.complete();
    await logout;

    // The sign-out's own clear, made before it asked the server and so
    // before the newer sign-in: nothing of that session is cleared after.
    verify(() => storage.clearAuthData()).called(1);
    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.authenticated);
    check(settled.token).equals('rotated-session-token');
    check(settled.user).equals(user);
    check(api.authToken).equals('rotated-session-token');
  });

  test(
    'newer committed session still owns auth data in connection error state',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      check(await notifier.login('first-user', 'password')).isTrue();
      api.loginToken = 'rotated-session-token';

      final logout = notifier.logout();
      await logoutEntered.future;
      check(await notifier.login('new-user', 'password')).isTrue();
      notifier.onAuthIssue();
      final errorState = container.read(authStateManagerProvider).requireValue;
      check(errorState.status).equals(AuthStatus.error);
      check(errorState.token).equals('rotated-session-token');

      releaseLogout.complete();
      await logout;

      // The sign-out's own clear, made before it asked the server and so
      // before the newer sign-in: nothing of that session is cleared after.
      verify(() => storage.clearAuthData()).called(1);
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.error);
      check(settled.token).equals('rotated-session-token');
      check(settled.user).equals(user);
      check(settled.isLoading).isFalse();
      check(api.authToken).equals('rotated-session-token');
    },
  );

  // A check of the server's addresses moved it off one whose proxy turned
  // requests away. Only the server accepting the session through the new
  // one signs back in; a refusal there leaves the session kept, for Retry,
  // and is not asked again for the same issue: the route refusing it too
  // would move the server back.
  test('a connection issue signs back in once a new route accepts', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });
    final api = _SuccessfulAuthApi();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => previousConfig),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(await notifier.login('user', 'password')).isTrue();
    notifier.onAuthIssue();

    final request = RequestOptions(path: '/api/v1/auths/');
    api.currentUserFailure = DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 401, data: const {'detail': '401 Unauthorized'}),
      type: DioExceptionType.badResponse,
    );
    check(await notifier.recheckSessionAfterRouteChange()).isFalse();
    final refused = container.read(authStateManagerProvider).requireValue;
    check(refused.status).equals(AuthStatus.error);
    check(refused.token).equals(token);
    check(refused.user).equals(user);

    api.currentUserFailure = null;
    final asked = api.currentUserCalls;
    check(await notifier.recheckSessionAfterRouteChange()).isFalse();
    check(api.currentUserCalls).equals(asked);

    check(await notifier.login('user', 'password')).isTrue();
    notifier.onAuthIssue();
    check(await notifier.recheckSessionAfterRouteChange()).isTrue();
    final restored = container.read(authStateManagerProvider).requireValue;
    check(restored.status).equals(AuthStatus.authenticated);
    check(restored.token).equals(token);
    check(restored.user).equals(user);
  });

  test('a session accepted on a route moved away from meanwhile keeps the '
      'connection issue', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });
    final moved = _SuccessfulAuthApi();
    final api = _SuccessfulAuthApi();
    var inUse = api;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWith((ref) => inUse),
        activeServerProvider.overrideWith((ref) async => previousConfig),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    addTearDown(moved.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(await notifier.login('user', 'password')).isTrue();
    notifier.onAuthIssue();

    final gate = api.currentUserGate = Completer<void>();
    final asked = api.currentUserCalls;
    final recheck = notifier.recheckSessionAfterRouteChange();
    while (api.currentUserCalls == asked) {
      await pumpEventQueue();
    }
    // The server moves on to another address while the first is asked.
    inUse = moved;
    container.invalidate(apiServiceProvider);
    gate.complete();

    check(await recheck).isFalse();
    final kept = container.read(authStateManagerProvider).requireValue;
    check(kept.status).equals(AuthStatus.error);
    check(kept.token).equals(token);
  });

  // The connection issue's Retry, behind a sign-in proxy whose own session
  // ran out: the server is asked before the kept session is shown signed in
  // again, so the app never flashes the chat while the proxy still turns
  // the session away.
  test('the connection issue Retry asks the server before showing the kept '
      'session signed in', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    var storedToken = '';
    when(() => storage.getAuthTokenStrict())
        .thenAnswer((_) async => storedToken);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.getLocalUserWithAvatar()).thenAnswer((_) async => user);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      storedToken = token;
      return true;
    });
    final api = _SuccessfulAuthApi();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => previousConfig),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(await notifier.login('user', 'password')).isTrue();
    notifier.onAuthIssue();
    final seen = <AuthStatus?>[];
    final watch = container.listen(
      authStateManagerProvider,
      (_, next) => seen.add(next.value?.status),
    );
    addTearDown(watch.close);

    // The proxy answers with its own sign-in page, not Open WebUI's.
    final request = RequestOptions(path: '/api/v1/auths/');
    api.currentUserFailure = DioException(
      requestOptions: request,
      response: Response<void>(requestOptions: request, statusCode: 302),
      type: DioExceptionType.badResponse,
    );
    await notifier.retryConnectionIssue();
    await pumpEventQueue();
    check(seen).not((it) => it.contains(AuthStatus.authenticated));
    final refused = container.read(authStateManagerProvider).requireValue;
    check(refused.status).equals(AuthStatus.error);
    check(refused.token).equals(token);
    check(refused.user).equals(user);

    // The proxy's sign-in page sent with a 401 refuses the route, not the
    // token, as every other request reads it.
    api.currentUserFailure = DioException(
      requestOptions: request,
      response: Response<void>(
        requestOptions: request,
        statusCode: 401,
        headers: Headers.fromMap({
          Headers.contentTypeHeader: ['text/html; charset=utf-8'],
        }),
      ),
      type: DioExceptionType.badResponse,
    );
    await notifier.retryConnectionIssue();
    await pumpEventQueue();
    check(seen).not((it) => it.contains(AuthStatus.authenticated));
    final pageRefused = container.read(authStateManagerProvider).requireValue;
    check(pageRefused.status).equals(AuthStatus.error);
    check(pageRefused.token).equals(token);

    // A proxy that holds the request until it times out has not answered,
    // but neither is the device offline: the issue stays shown.
    api.currentUserFailure = DioException(
      requestOptions: request,
      type: DioExceptionType.receiveTimeout,
    );
    await notifier.retryConnectionIssue();
    await pumpEventQueue();
    check(seen).not((it) => it.contains(AuthStatus.authenticated));
    final timedOut = container.read(authStateManagerProvider).requireValue;
    check(timedOut.status).equals(AuthStatus.error);
    check(timedOut.token).equals(token);

    // The proxy lets the session through again.
    api.currentUserFailure = null;
    await notifier.retryConnectionIssue();
    final restored = container.read(authStateManagerProvider).requireValue;
    check(restored.status).equals(AuthStatus.authenticated);
    check(restored.token).equals(token);

    // Back on the connection issue, a connection that could not even be
    // opened in time is offline (a network that drops the packets):
    // refreshed as on launch, which reads the stored session again. Last,
    // since a refresh shows the stored session signed in.
    notifier.onAuthIssue();
    check(container.read(authStateManagerProvider).requireValue.status)
        .equals(AuthStatus.error);
    api.currentUserFailure = DioException(
      requestOptions: request,
      type: DioExceptionType.connectionTimeout,
    );
    clearInteractions(storage);
    await notifier.retryConnectionIssue();
    await pumpEventQueue();
    verify(() => storage.getAuthTokenStrict()).called(greaterThanOrEqualTo(1));
  });

  test('a Retry refused on an address moved away from meanwhile keeps the '
      'session', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });
    final moved = _SuccessfulAuthApi();
    final api = _SuccessfulAuthApi();
    var inUse = api;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWith((ref) => inUse),
        activeServerProvider.overrideWith((ref) async => previousConfig),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    addTearDown(moved.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(await notifier.login('user', 'password')).isTrue();
    notifier.onAuthIssue();

    // The address being asked turns the session away, but only after the
    // server has moved on to another address.
    final request = RequestOptions(path: '/api/v1/auths/');
    api.currentUserFailure = DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 401, data: const {'detail': '401 Unauthorized'}),
      type: DioExceptionType.badResponse,
    );
    final gate = api.currentUserGate = Completer<void>();
    final asked = api.currentUserCalls;
    final retry = notifier.retryConnectionIssue();
    while (api.currentUserCalls == asked) {
      await pumpEventQueue();
    }
    inUse = moved;
    container.invalidate(apiServiceProvider);
    gate.complete();
    await retry;

    final kept = container.read(authStateManagerProvider).requireValue;
    check(kept.status).equals(AuthStatus.error);
    check(kept.token).equals(token);
  });

  test(
    'successful refresh carries newer session ownership past delayed logout',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getEffectiveActiveServerId())
          .thenAnswer((_) async => previousConfig.id);
      String? storedToken;
      when(() => storage.getAuthTokenStrict())
          .thenAnswer((_) async => storedToken ?? '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.getLocalUserWithAvatar())
          .thenAnswer((_) async => user);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        storedToken = invocation.namedArguments[#token] as String;
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      check(await notifier.login('first-user', 'password')).isTrue();
      api.loginToken = 'rotated-session-token';

      final logout = notifier.logout();
      await logoutEntered.future;
      check(await notifier.login('new-user', 'password')).isTrue();
      await notifier.refresh();
      final refreshed = container.read(authStateManagerProvider).requireValue;
      check(refreshed.status).equals(AuthStatus.authenticated);
      check(refreshed.token).equals('rotated-session-token');

      releaseLogout.complete();
      await logout;

      // The sign-out's own clear, made before it asked the server and so
      // before the newer sign-in: nothing of that session is cleared after.
      verify(() => storage.clearAuthData()).called(1);
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.authenticated);
      check(settled.token).equals('rotated-session-token');
      check(settled.user).equals(user);
      check(api.authToken).equals('rotated-session-token');
    },
  );

  test(
    'remote logout rejects a newer commit that reuses the revoked token',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      check(await notifier.login('first-user', 'password')).isTrue();

      final logout = notifier.logout();
      await logoutEntered.future;
      await check(notifier.login('same-token-user', 'password'))
          .throws<Exception>();
      releaseLogout.complete();
      await logout;

      verify(() => storage.clearAuthData()).called(1);
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.unauthenticated);
      check(settled.token).isNull();
      check(settled.user).isNull();
      check(settled.isLoading).isFalse();
      check(api.authToken).isNull();
    },
  );

  test(
    'dispatched logout with a lost response rejects same-token resurrection',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
        logoutFailure: StateError('logout response was lost'),
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      check(await notifier.login('first-user', 'password')).isTrue();

      final logout = notifier.logout();
      await logoutEntered.future;
      await check(notifier.login('same-token-user', 'password'))
          .throws<Exception>();
      releaseLogout.complete();
      await logout;

      verify(() => storage.clearAuthData()).called(1);
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.unauthenticated);
      check(settled.token).isNull();
      check(settled.user).isNull();
      check(settled.isLoading).isFalse();
      check(api.authToken).isNull();
    },
  );

  test(
    'interactive login accepts a byte-identical reissued token after logout',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      final api = _SuccessfulAuthApi();
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);

      check(await notifier.login('user', 'password')).isTrue();
      await notifier.logout();

      // Older Open WebUI servers (no jti, JWT_EXPIRES_IN=-1) deterministically
      // reissue the exact same bearer. A fresh interactive sign-in after the
      // logout has fully completed must accept it instead of throwing until
      // the app restarts.
      check(await notifier.login('user', 'password')).isTrue();

      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.authenticated);
      check(settled.token).equals('validated-proxy-token');
      check(settled.user).equals(user);
      check(api.authToken).equals('validated-proxy-token');
    },
  );

  test(
    'prevalidated proxy commit accepts a reissued token after logout',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
        (_) async => (
          configs: const [previousConfig],
          activeServerId: previousConfig.id,
          transactionId: 21,
        ),
      );
      when(
        () => storage.commitServerConfigCandidateSession(
          candidate: candidate,
          transactionId: 21,
          token: token,
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final canCommit =
            invocation.namedArguments[#canCommit] as bool Function();
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        if (!canCommit()) return false;
        await publish();
        return true;
      });
      final api = _SuccessfulAuthApi();
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);

      // The interactive login and the later proxy discovery hand back the
      // same deterministic bearer on pre-jti servers.
      check(await notifier.login('user', 'password')).isTrue();
      await notifier.logout();

      check(
        await notifier.commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: token,
          user: user,
        ),
      ).isTrue();

      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.authenticated);
      check(settled.token).equals(token);
    },
  );

  test('delayed logout completes cleanup after a newer login fails', () async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);

    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.clearAuthData()).thenAnswer((_) async {});
    _routeConditionalAuthClearToLegacyMock(storage);
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });

    final logoutEntered = Completer<void>();
    final releaseLogout = Completer<void>();
    final api = _SuccessfulAuthApi(
      serverConfig: const ServerConfig(
        id: 'previous',
        name: 'Previous',
        url: 'https://previous.example',
        customHeaders: {'Cookie': 'proxy_session=old'},
        isActive: true,
      ),
      logoutEntered: logoutEntered,
      releaseLogout: releaseLogout,
    );
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(await notifier.login('account-a', 'password')).isTrue();
    check(container.read(authStateManagerProvider).requireValue.user)
        .equals(user);
    api.loginFailure = StateError('new login rejected');

    final logout = notifier.logout();
    await logoutEntered.future;
    await expectLater(
      notifier.login('user', 'password'),
      throwsA(isA<Exception>()),
    );
    releaseLogout.complete();
    await logout;

    verify(() => storage.clearAuthData()).called(1);
    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.error);
    check(settled.token).isNull();
    check(settled.user).isNull();
    check(settled.isLoading).isFalse();
    // The clear finished before the server was asked, so nothing is left
    // to fence: the marker went with it.
    check(container.read(incompleteLogoutFenceProvider)).isFalse();
    final adapter = _RecordingAdapter();
    api.dio.httpClientAdapter = adapter;
    await api.dio.get<void>('/health');
    check(_hasCookieHeader(adapter.requests.single)).isFalse();
  });

  fakeTimeTest(
    'logout settles when a newer authentication attempt stays loading',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });

      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);
      check(await notifier.login('first-user', 'password')).isTrue();

      final newerCaptureEntered = Completer<void>();
      final releaseNewerCapture = Completer<void>();
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer((_) async {
        newerCaptureEntered.complete();
        await releaseNewerCapture.future;
        return null;
      });

      // The newer sign-in begins before the sign-out reaches its wait, and
      // stays loading: the sign-out goes on once the grace is over.
      final logout = notifier.logout();
      final newerLogin = notifier
          .login('new-user', 'password')
          .then<Object?>((value) => value, onError: (Object error) => error);
      await newerCaptureEntered.future;
      await logoutEntered.future;

      releaseLogout.complete();
      await logout;

      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.isLoading).isFalse();
      check(settled.token).isNull();
      check(settled.user).isNull();
      verify(() => storage.clearAuthData()).called(1);

      releaseNewerCapture.complete();
      await newerLogin;
    },
  );

  test(
    'failed logout keeps proxy cookies suppressed live and after restart',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);

      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.clearAuthData())
          .thenThrow(StateError('secure config rewrite failed'));
      _routeConditionalAuthClearToLegacyMock(storage);
      const cookieConfig = ServerConfig(
        id: 'proxy',
        name: 'Proxy',
        url: 'https://proxy.example',
        customHeaders: {'Cookie': 'proxy_session=secret'},
        isActive: true,
      );
      final api = _SuccessfulAuthApi(serverConfig: cookieConfig);
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);

      await container.read(authStateManagerProvider.notifier).logout();

      check(PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence))
          .equals(true);
      check(container.read(incompleteLogoutFenceProvider)).isTrue();
      final liveAdapter = _RecordingAdapter();
      api.dio.httpClientAdapter = liveAdapter;
      await api.dio.get<void>('/health');
      check(_hasCookieHeader(liveAdapter.requests.single)).isFalse();

      final rebuiltWorkerManager = WorkerManager();
      final rebuilt = ApiService(
        serverConfig: cookieConfig,
        workerManager: rebuiltWorkerManager,
        suppressCookieCustomHeader:
            PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) ??
            false,
      );
      final rebuiltAdapter = _RecordingAdapter();
      rebuilt.dio.httpClientAdapter = rebuiltAdapter;
      addTearDown(() {
        rebuilt.dispose();
        rebuiltWorkerManager.dispose();
      });
      await rebuilt.dio.get<void>('/health');
      check(_hasCookieHeader(rebuiltAdapter.requests.single)).isFalse();

      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.unauthenticated);
      check(settled.token).isNull();
      check(settled.error).isNotNull();
      // Every step is attempted once; a failed clear is finished by the next
      // start, not tried again here.
      verify(() => storage.clearAuthData()).called(1);
    },
  );

  test(
    'saved-credential validation suppresses Cookie behind logout fence',
    () async {
      SharedPreferences.setMockInitialValues({
        PreferenceKeys.incompleteLogoutFence: true,
      });
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      const cookieConfig = ServerConfig(
        id: 'saved-cookie-proxy',
        name: 'Saved Cookie proxy',
        url: 'https://proxy.example',
        customHeaders: {'cOoKiE': 'proxy_session=secret'},
      );
      final workerManager = WorkerManager();
      final api = container.read(savedCredentialAuthApiFactoryProvider)(
        serverConfig: cookieConfig,
        workerManager: workerManager,
      );
      addTearDown(() {
        api.dispose();
        workerManager.dispose();
      });
      final adapter = _RecordingAdapter();
      api.dio.httpClientAdapter = adapter;

      await api.dio.get<void>('/health');

      check(container.read(incompleteLogoutFenceProvider)).isTrue();
      check(_hasCookieHeader(adapter.requests.single)).isFalse();
    },
  );

  test(
    'saved-credential client observes a logout fence raised after creation',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      const cookieConfig = ServerConfig(
        id: 'racing-saved-cookie-proxy',
        name: 'Racing saved Cookie proxy',
        url: 'https://proxy.example',
        customHeaders: {'Cookie': 'proxy_session=secret'},
      );
      final workerManager = WorkerManager();
      final api = container.read(savedCredentialAuthApiFactoryProvider)(
        serverConfig: cookieConfig,
        workerManager: workerManager,
      );
      addTearDown(() {
        api.dispose();
        workerManager.dispose();
      });
      final adapter = _RecordingAdapter();
      api.dio.httpClientAdapter = adapter;

      await api.dio.get<void>('/health');
      container
          .read(incompleteLogoutFenceProvider.notifier)
          .setSuppressed(true);
      await api.dio.get<void>('/health');

      check(adapter.requests).length.equals(2);
      check(_hasCookieHeader(adapter.requests.first)).isTrue();
      check(_hasCookieHeader(adapter.requests.last)).isFalse();
    },
  );

  test(
    'restart fence blocks surviving bearer and credential restoration',
    () async {
      SharedPreferences.setMockInitialValues({
        PreferenceKeys.incompleteLogoutFence: true,
      });
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);

      final storage = _Storage();
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.clearAuthData())
          .thenThrow(StateError('Keychain still unavailable'));
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);

      final state = await container.read(authStateManagerProvider.future);

      check(state.status).equals(AuthStatus.unauthenticated);
      check(state.token).isNull();
      check(state.user).isNull();
      check(state.error).isNotNull();
      check(container.read(incompleteLogoutFenceProvider)).isTrue();
      verify(() => storage.clearAuthData()).called(1);
      verifyNever(() => storage.getAuthTokenStrict());
      verifyNever(() => storage.getSavedCredentials());
      verifyNever(() => storage.getSavedCredentialsStrict());
    },
  );

  test(
    'bootstrap surfaces exhausted credential Keychain failure as an error',
    () async {
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => null);
      when(() => storage.getSavedCredentialsStrict())
          .thenThrow(PlatformException(code: 'keychain-unavailable'));
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);

      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.error);
      final state = container.read(authStateManagerProvider).requireValue;

      check(state.status).equals(AuthStatus.error);
      check(state.token).isNull();
      check(state.error).equals('Failed to initialize authentication');
      verify(() => storage.getSavedCredentialsStrict()).called(1);
      verifyNever(() => storage.getSavedCredentials());
    },
  );

  test(
    'stored-token validation cannot publish over a newer committed login',
    () async {
      const storedToken = 'persisted-old-session-token';
      const storedUser = User(
        id: 'stored-user',
        username: 'stored',
        email: 'stored@example.test',
        role: 'user',
      );
      final storage = _Storage();
      when(() => storage.getEffectiveActiveServerId())
          .thenAnswer((_) async => previousConfig.id);
      when(() => storage.getAuthTokenStrict())
          .thenAnswer((_) async => storedToken);
      when(() => storage.getLocalUserWithAvatar())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
        (_) async => (
          configs: const [previousConfig],
          activeServerId: previousConfig.id,
          transactionId: 81,
        ),
      );
      when(
        () => storage.commitServerConfigCandidateSession(
          candidate: candidate,
          transactionId: 81,
          token: token,
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final canCommit =
            invocation.namedArguments[#canCommit] as bool Function();
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        if (!canCommit()) return false;
        await publish();
        return true;
      });

      final backgroundUser = Completer<User>();
      final api = _GatedStoredTokenApi(backgroundUser);
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);

      await container.read(authStateManagerProvider.future);
      await api.requestStarted.future;
      final notifier = container.read(authStateManagerProvider.notifier);
      check(
        await notifier.commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: token,
          user: user,
        ),
      ).isTrue();

      backgroundUser.complete(storedUser);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.authenticated);
      check(settled.token).equals(token);
      check(settled.user).equals(user);
      // The client up is still the account's before: it gets none of this.
      check(api.authToken).isNull();
      check(
        container
            .read(apiAuthTokenMirrorProvider.notifier)
            .tokenFor(candidate.id),
      ).equals(token);
    },
  );

  test('slow auth refresh cannot overwrite a newer login', () async {
    final storage = _Storage();
    final refreshReadEntered = Completer<void>();
    final releaseRefreshRead = Completer<void>();
    var tokenReads = 0;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async {
      tokenReads++;
      if (tokenReads == 1) return '';
      refreshReadEntered.complete();
      await releaseRefreshRead.future;
      return null;
    });
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 1, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });

    final api = _SuccessfulAuthApi();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(() {
      if (!releaseRefreshRead.isCompleted) releaseRefreshRead.complete();
      container.dispose();
      api.dispose();
    });
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);

    final refresh = notifier.refresh();
    await refreshReadEntered.future;
    check(await notifier.login('user', 'password')).isTrue();
    releaseRefreshRead.complete();
    await refresh;

    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.authenticated);
    check(settled.token).equals(token);
    check(settled.user).equals(user);
    check(api.authToken).equals(token);
  });

  test(
    'refresh clears a rejected API key live before secure cleanup settles',
    () async {
      const rejectedApiKey = 'sk-rejected-stored-credential';
      final storage = _Storage();
      when(() => storage.getEffectiveActiveServerId())
          .thenAnswer((_) async => previousConfig.id);
      var tokenReads = 0;
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async {
        tokenReads++;
        return tokenReads == 1 ? token : rejectedApiKey;
      });
      when(() => storage.getLocalUserWithAvatar())
          .thenAnswer((_) async => user);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      final cleanupEntered = Completer<void>();
      final releaseCleanup = Completer<void>();
      when(
        () => storage.clearActiveAccountAuthDataIf(
          canClear: any(named: 'canClear'),
        ),
      ).thenAnswer((invocation) async {
        cleanupEntered.complete();
        await releaseCleanup.future;
        final canClear =
            invocation.namedArguments[#canClear] as bool Function();
        return canClear();
      });

      final api = _SuccessfulAuthApi();
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(() {
        if (!releaseCleanup.isCompleted) releaseCleanup.complete();
        container.dispose();
        api.dispose();
      });

      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.authenticated);
      check(api.authToken).equals(token);

      final refresh = container
          .read(authStateManagerProvider.notifier)
          .refresh();
      await cleanupEntered.future;

      final rejected = container.read(authStateManagerProvider).requireValue;
      check(rejected.status).equals(AuthStatus.credentialError);
      check(rejected.token).isNull();
      check(rejected.user).isNull();
      check(api.authToken).isNull();

      releaseCleanup.complete();
      await refresh;
    },
  );

  test(
    'bootstrap silent login reuses its one strict credential snapshot',
    () async {
      const savedCredentials = {
        'serverId': 'previous',
        'username': 'jwt_user',
        'password': token,
        'authType': 'token',
        'savedAt': '2026-01-01T00:00:00.000Z',
      };
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => null);
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => savedCredentials);
      when(
        () => storage.captureSavedServerSessionOwnership(previousConfig.id),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: false),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: token,
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          expectedSavedCredentials: savedCredentials,
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      final tempApis = <_SuccessfulAuthApi>[];
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
          savedCredentialAuthApiFactoryProvider.overrideWithValue(({
            required serverConfig,
            required workerManager,
          }) {
            final api = _SuccessfulAuthApi(serverConfig: serverConfig);
            tempApis.add(api);
            return api;
          }),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(() {
        container.dispose();
        for (final api in tempApis) {
          api.dispose();
        }
      });

      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.authenticated);

      final state = container.read(authStateManagerProvider).requireValue;
      check(state.token).equals(token);
      check(state.user).equals(user);
      verify(() => storage.getSavedCredentialsStrict()).called(1);
      verifyNever(() => storage.getSavedCredentials());
    },
  );

  test(
    'foreground silent login preserves its terminal failure state',
    () async {
      const savedCredentials = <String, String>{
        'serverId': 'previous',
        'username': 'user',
        'password': 'password',
        'authType': 'credentials',
      };
      final request = RequestOptions(path: '/api/v1/auths/signin');
      final cases = <({Object error, AuthStatus status})>[
        (
          error: DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: request, statusCode: 401, data: const {'detail': '401 Unauthorized'}),
          ),
          status: AuthStatus.credentialError,
        ),
        (
          error: DioException(
            requestOptions: request,
            type: DioExceptionType.connectionError,
            error: const SocketException('offline'),
          ),
          status: AuthStatus.error,
        ),
      ];

      for (final testCase in cases) {
        SharedPreferences.setMockInitialValues({});
        PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
        final storage = _Storage();
        when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
        var strictCredentialReads = 0;
        when(() => storage.getSavedCredentialsStrict()).thenAnswer((_) async {
          strictCredentialReads += 1;
          return strictCredentialReads == 1 ? null : savedCredentials;
        });
        when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
        when(
          () => storage.captureSavedServerSessionOwnership(previousConfig.id),
        ).thenAnswer(
          (_) async =>
              (revision: 1, serverConfig: previousConfig, requireActive: false),
        );
        when(() => storage.deleteSavedCredentialsIfMatches(savedCredentials))
            .thenAnswer((_) async => true);

        final tempApis = <_SuccessfulAuthApi>[];
        final container = ProviderContainer(
          overrides: [
            optimizedStorageServiceProvider.overrideWithValue(storage),
            apiServiceProvider.overrideWithValue(null),
            savedCredentialAuthApiFactoryProvider.overrideWithValue(({
              required serverConfig,
              required workerManager,
            }) {
              final api = _SuccessfulAuthApi(serverConfig: serverConfig)
                ..loginFailure = testCase.error;
              tempApis.add(api);
              return api;
            }),
            defaultModelProvider.overrideWith((ref) async => null),
          ],
        );
        try {
          await container.read(authStateManagerProvider.future);
          await _waitForAuthStatus(container, AuthStatus.unauthenticated);

          check(
            await container
                .read(authStateManagerProvider.notifier)
                .silentLogin(),
          ).isFalse();
          final settled = container.read(authStateManagerProvider).requireValue;
          check(settled.status).equals(testCase.status);
          check(settled.isLoading).isFalse();
          check(settled.error).isNotNull();
          verifyNever(() => storage.getSavedCredentials());
        } finally {
          container.dispose();
          for (final api in tempApis) {
            api.dispose();
          }
          PreferencesStore.debugReset();
        }
      }
    },
  );

  test(
    'foreground silent login settles when saved-credential storage throws',
    () async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      var strictCredentialReads = 0;
      when(() => storage.getSavedCredentialsStrict()).thenAnswer((_) async {
        strictCredentialReads += 1;
        if (strictCredentialReads == 1) return null;
        throw PlatformException(code: 'keychain-unavailable');
      });
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});

      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(null),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);

      check(
        await container.read(authStateManagerProvider.notifier).silentLogin(),
      ).isFalse();

      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.error);
      check(settled.isLoading).isFalse();
      check(settled.error).isNotNull();
      verifyNever(() => storage.getSavedCredentials());
    },
  );

  test(
    'authenticated publish rolls back when logout fence clearing is uncertain',
    () async {
      for (final failFenceRestore in [false, true]) {
        SharedPreferences.setMockInitialValues({});
        final preferences = await FlutterKeyValueStore.load();
        PreferencesStore.debugOverride(preferences);

        final storage = _Storage();
        when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
        when(() => storage.getSavedCredentialsStrict())
            .thenAnswer((_) async => null);
        when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
        when(
          () => storage.captureServerSessionOwnership(
            validatedConfig: any(named: 'validatedConfig'),
            requireActive: true,
          ),
        ).thenAnswer(
          (_) async =>
              (revision: 1, serverConfig: previousConfig, requireActive: true),
        );
        when(
          () => storage.commitExistingServerSession(
            ownership: any(named: 'ownership'),
            token: any(named: 'token'),
            canCommit: any(named: 'canCommit'),
            publish: any(named: 'publish'),
            rememberedCredentials: any(named: 'rememberedCredentials'),
            onRollbackUncertain: any(named: 'onRollbackUncertain'),
          ),
        ).thenAnswer((invocation) async {
          final publish =
              invocation.namedArguments[#publish] as FutureOr<void> Function();
          await publish();
          return true;
        });
        final api = _SuccessfulAuthApi();
        final container = ProviderContainer(
          overrides: [
            optimizedStorageServiceProvider.overrideWithValue(storage),
            apiServiceProvider.overrideWithValue(api),
            defaultModelProvider.overrideWith((ref) async => null),
          ],
        );
        try {
          await container.read(authStateManagerProvider.future);
          await _waitForAuthStatus(container, AuthStatus.unauthenticated);
          check(
            await container
                .read(incompleteLogoutFenceProvider.notifier)
                .mark(),
          ).isTrue();
          PreferencesStore.debugOverride(
            preferences,
            writeInterceptor: (prefs, key, value) async {
              if (key == PreferenceKeys.incompleteLogoutFence &&
                  (value == null || failFenceRestore)) {
                return false;
              }
              return null;
            },
          );

          await expectLater(
            container
                .read(authStateManagerProvider.notifier)
                .login('user', 'password'),
            throwsA(isA<Exception>()),
          );

          final settled = container.read(authStateManagerProvider).requireValue;
          check(settled.token).isNull();
          check(settled.user).isNull();
          check(settled.isLoading).isFalse();
          check(container.read(incompleteLogoutFenceProvider)).isTrue();
          check(PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence))
              .equals(true);
        } finally {
          container.dispose();
          api.dispose();
          PreferencesStore.debugReset();
        }
      }
    },
  );

  test(
    'newer logout wins while an older login fence clear is delayed',
    () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await FlutterKeyValueStore.load();
      PreferencesStore.debugOverride(preferences);

      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      // The sign-in cannot finish the earlier sign-out: its commit lifts it.
      final clears = [() => throw StateError('refused')];
      when(() => storage.clearAuthData())
          .thenAnswer((_) async => clears.isEmpty ? null : clears.removeLast()());
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });

      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      final clearEntered = Completer<void>();
      final releaseClear = Completer<void>();
      try {
        await container.read(authStateManagerProvider.future);
        await _waitForAuthStatus(container, AuthStatus.unauthenticated);
        check(
          await container
              .read(incompleteLogoutFenceProvider.notifier)
              .mark(),
        ).isTrue();

        PreferencesStore.debugOverride(
          preferences,
          writeInterceptor: (prefs, key, value) async {
            if (key == PreferenceKeys.incompleteLogoutFence &&
                value == null &&
                !clearEntered.isCompleted) {
              clearEntered.complete();
              await releaseClear.future;
            }
            return null;
          },
        );

        final notifier = container.read(authStateManagerProvider.notifier);
        final login = notifier.login('user', 'password');
        // Handled before the gated write is released: the logout may reject it.
        final loginExpectation = expectLater(login, throwsA(isA<Exception>()));
        await clearEntered.future;
        final logout = notifier.logout();
        releaseClear.complete();

        await logoutEntered.future;
        await loginExpectation;
        check(
          container.read(authStateManagerProvider).requireValue.isAuthenticated,
        ).isFalse();
        // The sign-out set its marker after the older sign-in's delayed clear
        // of it, then cleared session and marker before asking the server.
        verify(() => storage.clearAuthData()).called(2);
        check(PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence))
            .isNull();

        releaseLogout.complete();
        await logout;
      } finally {
        if (!releaseClear.isCompleted) releaseClear.complete();
        if (!releaseLogout.isCompleted) releaseLogout.complete();
        container.dispose();
        api.dispose();
        PreferencesStore.debugReset();
      }
    },
  );

  test(
    'newer login clears a pending logout fence before publication',
    () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await FlutterKeyValueStore.load();
      PreferencesStore.debugOverride(preferences);

      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(() => storage.clearAuthData()).thenAnswer((_) async {});
      _routeConditionalAuthClearToLegacyMock(storage);
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });

      final logoutEntered = Completer<void>();
      final releaseLogout = Completer<void>();
      final api = _SuccessfulAuthApi(
        logoutEntered: logoutEntered,
        releaseLogout: releaseLogout,
      );
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      final trueWriteEntered = Completer<void>();
      final releaseTrueWrite = Completer<void>();
      try {
        await container.read(authStateManagerProvider.future);
        await _waitForAuthStatus(container, AuthStatus.unauthenticated);
        PreferencesStore.debugOverride(
          preferences,
          writeInterceptor: (prefs, key, value) async {
            if (key == PreferenceKeys.incompleteLogoutFence &&
                value == true &&
                !trueWriteEntered.isCompleted) {
              trueWriteEntered.complete();
              await releaseTrueWrite.future;
            }
            return null;
          },
        );

        final notifier = container.read(authStateManagerProvider.notifier);
        final logout = notifier.logout();
        await trueWriteEntered.future;
        final login = notifier.login('user', 'password');
        releaseTrueWrite.complete();

        check(await login).isTrue();
        await logoutEntered.future;
        check(PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence))
            .isNull();
        releaseLogout.complete();
        await logout;

        final settled = container.read(authStateManagerProvider).requireValue;
        check(settled.status).equals(AuthStatus.authenticated);
        check(settled.token).equals(token);
        check(settled.user).equals(user);
        check(PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence))
            .isNull();
      } finally {
        if (!releaseTrueWrite.isCompleted) releaseTrueWrite.complete();
        if (!releaseLogout.isCompleted) releaseLogout.complete();
        container.dispose();
        api.dispose();
        PreferencesStore.debugReset();
      }
    },
  );

  test('stale token invalidation cannot overwrite a newer login', () async {
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: 71,
      ),
    );
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: candidate,
        transactionId: 71,
        token: token,
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });
    when(
      () => storage.captureServerSessionOwnership(
        validatedConfig: any(named: 'validatedConfig'),
        requireActive: true,
      ),
    ).thenAnswer(
      (_) async =>
          (revision: 2, serverConfig: previousConfig, requireActive: true),
    );
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        rememberedCredentials: any(named: 'rememberedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });
    final invalidationDeleteEntered = Completer<void>();
    final releaseInvalidationDelete = Completer<void>();
    when(() => storage.deleteAuthTokenIfMatches(token)).thenAnswer((_) async {
      invalidationDeleteEntered.complete();
      await releaseInvalidationDelete.future;
      return true;
    });
    when(() => storage.clearUserScopedAuthData()).thenAnswer((_) async {});

    final api = _SuccessfulAuthApi();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(
      await notifier.commitPrevalidatedProxySession(
        serverConfig: candidate,
        token: token,
        user: user,
      ),
    ).isTrue();

    final invalidation = notifier.onTokenInvalidated();
    await invalidationDeleteEntered.future;
    final rejected = container.read(authStateManagerProvider).requireValue;
    check(rejected.status).equals(AuthStatus.tokenExpired);
    check(rejected.token).isNull();
    check(rejected.user).isNull();
    check(api.authToken).isNull();
    check(await notifier.login('user', 'password')).isTrue();
    releaseInvalidationDelete.complete();
    await invalidation;

    verifyNever(() => storage.clearUserScopedAuthData());
    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.authenticated);
    check(settled.token).equals(token);
    check(settled.user).equals(user);
    check(settled.isLoading).isFalse();
  });

  test(
    'max-retry token invalidation still clears the rejected bearer',
    () async {
      final storage = _Storage();
      when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
      when(() => storage.getSavedCredentialsStrict())
          .thenAnswer((_) async => null);
      when(() => storage.getSavedCredentials()).thenAnswer((_) async => null);
      when(() => storage.deleteAuthTokenIfMatches(token))
          .thenAnswer((_) async => true);
      when(() => storage.clearUserScopedAuthData()).thenAnswer((_) async {});
      when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
      when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
          .thenAnswer((_) async {});
      when(
        () => storage.captureServerSessionOwnership(
          validatedConfig: any(named: 'validatedConfig'),
          requireActive: true,
        ),
      ).thenAnswer(
        (_) async =>
            (revision: 1, serverConfig: previousConfig, requireActive: true),
      );
      when(
        () => storage.commitExistingServerSession(
          ownership: any(named: 'ownership'),
          token: any(named: 'token'),
          canCommit: any(named: 'canCommit'),
          publish: any(named: 'publish'),
          rememberedCredentials: any(named: 'rememberedCredentials'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
        ),
      ).thenAnswer((invocation) async {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      });

      final api = _SuccessfulAuthApi();
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(api.dispose);
      await container.read(authStateManagerProvider.future);
      await _waitForAuthStatus(container, AuthStatus.unauthenticated);
      final notifier = container.read(authStateManagerProvider.notifier);

      for (var attempt = 0; attempt < 4; attempt++) {
        check(await notifier.login('user', 'password')).isTrue();
        await notifier.onTokenInvalidated();
      }

      verify(() => storage.deleteAuthTokenIfMatches(token)).called(4);
      final settled = container.read(authStateManagerProvider).requireValue;
      check(settled.status).equals(AuthStatus.error);
      check(settled.token).isNull();
      check(settled.user).isNull();
      check(settled.isLoading).isFalse();
      check(api.authToken).isNull();
    },
  );

  test(
    'proxy rollback uncertainty fences every foreground auth producer',
    () async {
      for (final mode in _MixedAuthMode.values) {
        final storage = _Storage();
        when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
        when(() => storage.getSavedCredentialsStrict())
            .thenAnswer((_) async => null);
        when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
        when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
            .thenAnswer((_) async {});
        var stageCall = 39;
        when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
          (_) async => (
            configs: const [previousConfig],
            activeServerId: previousConfig.id,
            transactionId: ++stageCall,
          ),
        );
        when(
          () => storage.discardServerConfigCandidate(
            candidate: candidate,
            transactionId: any(named: 'transactionId'),
          ),
        ).thenAnswer((_) async => false);

        final proxyCommitEntered = Completer<void>();
        final releaseProxyCommit = Completer<void>();
        var proxyCommitCall = 0;
        when(
          () => storage.commitServerConfigCandidateSession(
            candidate: candidate,
            transactionId: any(named: 'transactionId'),
            token: token,
            canCommit: any(named: 'canCommit'),
            publish: any(named: 'publish'),
            onRollbackUncertain: any(named: 'onRollbackUncertain'),
          ),
        ).thenAnswer((invocation) async {
          if (++proxyCommitCall == 1) {
            final publish =
                invocation.namedArguments[#publish]
                    as FutureOr<void> Function();
            await publish();
            return true;
          }
          proxyCommitEntered.complete();
          await releaseProxyCommit.future;
          final poison =
              invocation.namedArguments[#onRollbackUncertain]
                  as void Function();
          poison();
          throw const ServerConfigSessionRollbackException(
            commitError: 'candidate write failed',
            rollbackError: 'baseline restore failed',
          );
        });

        when(
          () => storage.captureServerSessionOwnership(
            validatedConfig: any(named: 'validatedConfig'),
            requireActive: true,
          ),
        ).thenAnswer(
          (_) async =>
              (revision: 1, serverConfig: previousConfig, requireActive: true),
        );

        final normalCommitEntered = Completer<void>();
        final releaseNormalCommit = Completer<void>();
        when(
          () => storage.commitExistingServerSession(
            ownership: any(named: 'ownership'),
            token: any(named: 'token'),
            canCommit: any(named: 'canCommit'),
            publish: any(named: 'publish'),
            rememberedCredentials: any(named: 'rememberedCredentials'),
            onRollbackUncertain: any(named: 'onRollbackUncertain'),
          ),
        ).thenAnswer((invocation) async {
          normalCommitEntered.complete();
          await releaseNormalCommit.future;
          final canCommit =
              invocation.namedArguments[#canCommit] as bool Function();
          if (!canCommit()) return false;
          final publish =
              invocation.namedArguments[#publish] as FutureOr<void> Function();
          await publish();
          return true;
        });

        final api = _SuccessfulAuthApi();
        final container = ProviderContainer(
          overrides: [
            optimizedStorageServiceProvider.overrideWithValue(storage),
            apiServiceProvider.overrideWithValue(api),
            defaultModelProvider.overrideWith((ref) async => null),
          ],
        );
        try {
          await container.read(authStateManagerProvider.future);
          await _waitForAuthStatus(container, AuthStatus.unauthenticated);
          final notifier = container.read(authStateManagerProvider.notifier);
          check(
            await notifier.commitPrevalidatedProxySession(
              serverConfig: candidate,
              token: token,
              user: user,
            ),
          ).isTrue();

          final proxyFailure = notifier.commitPrevalidatedProxySession(
            serverConfig: candidate,
            token: token,
            user: user,
          );
          await proxyCommitEntered.future;
          final normalLogin = switch (mode) {
            _MixedAuthMode.password => notifier.login('user', 'password'),
            _MixedAuthMode.token => notifier.loginWithApiKey(token),
            _MixedAuthMode.ldap => notifier.ldapLogin('user', 'password'),
          };
          await normalCommitEntered.future;

          releaseProxyCommit.complete();
          await expectLater(proxyFailure, throwsA(isA<Exception>()));
          releaseNormalCommit.complete();
          check(await normalLogin).isFalse();

          final settled = container.read(authStateManagerProvider).requireValue;
          check(settled.status).equals(AuthStatus.unauthenticated);
          check(settled.token).isNull();
          check(settled.user).isNull();
          check(settled.isLoading).isFalse();
        } finally {
          container.dispose();
          api.dispose();
        }
      }
    },
  );

  test('proxy rollback uncertainty fences saved-credential login', () async {
    const savedCredentials = <String, String>{
      'serverId': 'previous',
      'username': 'jwt_user',
      'password': token,
      'authType': 'token',
    };
    final storage = _Storage();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    var strictCredentialReads = 0;
    when(() => storage.getSavedCredentialsStrict()).thenAnswer((_) async {
      strictCredentialReads += 1;
      return strictCredentialReads == 1 ? null : savedCredentials;
    });
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => storage.saveLocalUserWithAvatar(user, avatarUrl: null))
        .thenAnswer((_) async {});
    when(() => storage.captureSavedServerSessionOwnership(previousConfig.id))
        .thenAnswer(
          (_) async =>
              (revision: 1, serverConfig: previousConfig, requireActive: false),
        );
    var stageCall = 49;
    when(() => storage.stageServerConfigCandidate(candidate)).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: ++stageCall,
      ),
    );
    when(
      () => storage.discardServerConfigCandidate(
        candidate: candidate,
        transactionId: any(named: 'transactionId'),
      ),
    ).thenAnswer((_) async => false);

    final proxyCommitEntered = Completer<void>();
    final releaseProxyCommit = Completer<void>();
    var proxyCommitCall = 0;
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: candidate,
        transactionId: any(named: 'transactionId'),
        token: token,
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      if (++proxyCommitCall == 1) {
        final publish =
            invocation.namedArguments[#publish] as FutureOr<void> Function();
        await publish();
        return true;
      }
      proxyCommitEntered.complete();
      await releaseProxyCommit.future;
      final poison =
          invocation.namedArguments[#onRollbackUncertain] as void Function();
      poison();
      throw const ServerConfigSessionRollbackException(
        commitError: 'candidate write failed',
        rollbackError: 'baseline restore failed',
      );
    });

    final silentCommitEntered = Completer<void>();
    final releaseSilentCommit = Completer<void>();
    when(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        expectedSavedCredentials: any(named: 'expectedSavedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      silentCommitEntered.complete();
      await releaseSilentCommit.future;
      final canCommit =
          invocation.namedArguments[#canCommit] as bool Function();
      if (!canCommit()) return false;
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return true;
    });

    final api = _SuccessfulAuthApi();
    final savedCredentialApis = <_SuccessfulAuthApi>[];
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        serverConfigsProvider.overrideWith((ref) async => [previousConfig]),
        savedCredentialAuthApiFactoryProvider.overrideWithValue(({
          required serverConfig,
          required workerManager,
        }) {
          final created = _SuccessfulAuthApi(serverConfig: serverConfig);
          savedCredentialApis.add(created);
          return created;
        }),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(api.dispose);
    addTearDown(() {
      for (final created in savedCredentialApis) {
        created.dispose();
      }
    });
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    final notifier = container.read(authStateManagerProvider.notifier);
    check(
      await notifier.commitPrevalidatedProxySession(
        serverConfig: candidate,
        token: token,
        user: user,
      ),
    ).isTrue();

    final proxyFailure = notifier.commitPrevalidatedProxySession(
      serverConfig: candidate,
      token: token,
      user: user,
    );
    await proxyCommitEntered.future;
    final silentLogin = notifier.silentLogin();
    await silentCommitEntered.future;

    releaseProxyCommit.complete();
    await expectLater(proxyFailure, throwsA(isA<Exception>()));
    releaseSilentCommit.complete();
    check(await silentLogin).isFalse();
    verify(
      () => storage.commitExistingServerSession(
        ownership: any(named: 'ownership'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        expectedSavedCredentials: any(named: 'expectedSavedCredentials'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).called(1);

    final settled = container.read(authStateManagerProvider).requireValue;
    check(settled.status).equals(AuthStatus.unauthenticated);
    check(settled.token).isNull();
    check(settled.user).isNull();
    check(settled.isLoading).isFalse();
  });

  // A trusted-proxy sign-in for an added account commits it as the active
  // one. Left while that commit waited on storage, the addition ended, but
  // the commit went on to make the new account active after the user left.
  test('a proxy sign-in for an addition left mid-commit keeps the account it '
      'was added from', () async {
    const addedToken = 'added-proxy-token';
    const addedUser = User(
      id: 'added-user',
      username: 'added',
      email: 'added@example.test',
      role: 'user',
    );
    final storage = _Storage();
    // As storage does: the token a commit saved is the one read back.
    var savedToken = '';
    when(() => storage.getAuthTokenStrict())
        .thenAnswer((_) async => savedToken);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    for (final signedIn in [user, addedUser]) {
      when(
        () => storage.saveLocalUserWithAvatar(
          signedIn,
          avatarUrl: any(named: 'avatarUrl'),
        ),
      ).thenAnswer((_) async {});
    }
    var stageCall = 40;
    when(() => storage.stageServerConfigCandidate(any())).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: ++stageCall,
      ),
    );
    when(
      () => storage.discardServerConfigCandidate(
        candidate: any(named: 'candidate'),
        transactionId: any(named: 'transactionId'),
      ),
    ).thenAnswer((_) async => true);
    final addedCommitEntered = Completer<void>();
    final releaseAddedCommit = Completer<void>();
    final published = <String>[];
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: any(named: 'candidate'),
        transactionId: any(named: 'transactionId'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final committing =
          invocation.namedArguments[#candidate] as ServerConfig;
      final canCommit =
          invocation.namedArguments[#canCommit] as bool Function();
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      if (committing.id == candidate.id) {
        addedCommitEntered.complete();
        await releaseAddedCommit.future;
      }
      // As the storage does: a commit no longer owned leaves the account
      // active before it as it was.
      if (!canCommit()) return false;
      savedToken = invocation.namedArguments[#token] as String;
      await publish();
      published.add(committing.id);
      return true;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    // The account the addition begins from is signed in.
    check(
      await container
          .read(authStateManagerProvider.notifier)
          .commitPrevalidatedProxySession(
            serverConfig: previousConfig,
            token: token,
            user: user,
          ),
    ).isTrue();

    final addition = container.read(accountAdditionOriginProvider.notifier)
      ..begin(PrimaryAccountRef.openWebUi(previousConfig.id));
    final adding = container
        .read(authActionsProvider)
        .commitPrevalidatedProxySession(
          serverConfig: candidate,
          token: addedToken,
          user: addedUser,
          canCommit: addition.stillInProgress(),
        );
    await addedCommitEntered.future;
    // The user leaves the connection page, which ends the addition.
    addition.end(PrimaryAccountRef.openWebUi(previousConfig.id));
    releaseAddedCommit.complete();

    check(await adding).isFalse();
    check(published).deepEquals([previousConfig.id]);
    final auth = container.read(authStateManagerProvider).requireValue;
    check(auth.status).equals(AuthStatus.authenticated);
    check(auth.token).equals(token);
    check(auth.user).equals(user);
    check(auth.isLoading).isFalse();
  });

  // Stopped by its addition ending rather than by a newer sign-in, the
  // proxy sign-in still owns the loading state it set, and settles it.
  test('a proxy sign-in for an addition already left settles back', () async {
    const addedUser = User(
      id: 'added-user',
      username: 'added',
      email: 'added@example.test',
      role: 'user',
    );
    final storage = _Storage();
    // As storage does: the token a commit saved is the one read back.
    var savedToken = '';
    when(() => storage.getAuthTokenStrict())
        .thenAnswer((_) async => savedToken);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        user,
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    var stageCall = 60;
    when(() => storage.stageServerConfigCandidate(any())).thenAnswer(
      (_) async => (
        configs: const [previousConfig],
        activeServerId: previousConfig.id,
        transactionId: ++stageCall,
      ),
    );
    when(
      () => storage.discardServerConfigCandidate(
        candidate: any(named: 'candidate'),
        transactionId: any(named: 'transactionId'),
      ),
    ).thenAnswer((_) async => true);
    when(
      () => storage.commitServerConfigCandidateSession(
        candidate: any(named: 'candidate'),
        transactionId: any(named: 'transactionId'),
        token: any(named: 'token'),
        canCommit: any(named: 'canCommit'),
        publish: any(named: 'publish'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
      ),
    ).thenAnswer((invocation) async {
      final canCommit =
          invocation.namedArguments[#canCommit] as bool Function();
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      if (!canCommit()) return false;
      savedToken = invocation.namedArguments[#token] as String;
      await publish();
      return true;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await _waitForAuthStatus(container, AuthStatus.unauthenticated);
    check(
      await container
          .read(authStateManagerProvider.notifier)
          .commitPrevalidatedProxySession(
            serverConfig: previousConfig,
            token: token,
            user: user,
          ),
    ).isTrue();

    final addition = container.read(accountAdditionOriginProvider.notifier)
      ..begin(PrimaryAccountRef.openWebUi(previousConfig.id));
    final stillAdding = addition.stillInProgress();
    // Left before the sign-in it began reaches auth.
    addition.end(PrimaryAccountRef.openWebUi(previousConfig.id));

    check(
      await container
          .read(authActionsProvider)
          .commitPrevalidatedProxySession(
            serverConfig: candidate,
            token: 'added-proxy-token',
            user: addedUser,
            canCommit: stillAdding,
          ),
    ).isFalse();
    final auth = container.read(authStateManagerProvider).requireValue;
    check(auth.isLoading).isFalse();
    check(auth.status).equals(AuthStatus.authenticated);
    check(auth.token).equals(token);
  });
}

enum _MixedAuthMode { password, token, ldap }

final class _GatedStoredTokenApi extends ApiService {
  _GatedStoredTokenApi(Completer<User> response)
    : this._withWorker(response, WorkerManager());

  _GatedStoredTokenApi._withWorker(this.response, this._ownedWorkerManager)
    : super(
        serverConfig: const ServerConfig(
          id: 'previous',
          name: 'Previous',
          url: 'https://previous.example',
          isActive: true,
        ),
        workerManager: _ownedWorkerManager,
      );

  final Completer<User> response;
  final WorkerManager _ownedWorkerManager;
  final Completer<void> requestStarted = Completer<void>();

  @override
  void dispose() {
    super.dispose();
    _ownedWorkerManager.dispose();
  }

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) {
    if (!requestStarted.isCompleted) requestStarted.complete();
    return response.future;
  }
}

final class _SuccessfulAuthApi extends ApiService {
  _SuccessfulAuthApi({
    ServerConfig? serverConfig,
    Completer<void>? logoutEntered,
    Completer<void>? releaseLogout,
    Object? logoutFailure,
  }) : this._withWorker(
         serverConfig: serverConfig,
         logoutEntered: logoutEntered,
         releaseLogout: releaseLogout,
         logoutFailure: logoutFailure,
         workerManager: WorkerManager(),
       );

  // The explicit parameter is also retained for deterministic test teardown.
  // ignore: use_super_parameters
  _SuccessfulAuthApi._withWorker({
    ServerConfig? serverConfig,
    this.logoutEntered,
    this.releaseLogout,
    this.logoutFailure,
    required WorkerManager workerManager,
  }) : _ownedWorkerManager = workerManager,
       super(
         serverConfig:
             serverConfig ??
             const ServerConfig(
               id: 'previous',
               name: 'Previous',
               url: 'https://previous.example',
               isActive: true,
             ),
         workerManager: workerManager,
       );

  int loginCalls = 0;
  final WorkerManager _ownedWorkerManager;
  final Completer<void>? logoutEntered;
  final Completer<void>? releaseLogout;
  final Object? logoutFailure;
  Object? loginFailure;
  Object? currentUserFailure;
  int currentUserCalls = 0;
  Completer<void>? currentUserGate;
  String loginToken = 'validated-proxy-token';

  @override
  void dispose() {
    super.dispose();
    _ownedWorkerManager.dispose();
  }

  @override
  Future<Map<String, dynamic>> login(String username, String password) async {
    loginCalls++;
    if (loginFailure case final failure?) throw failure;
    return {'token': loginToken};
  }

  @override
  Future<Map<String, dynamic>> ldapLogin(
    String username,
    String password,
  ) async => const {'token': 'validated-proxy-token'};

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    currentUserCalls++;
    if (currentUserGate case final gate?) await gate.future;
    if (currentUserFailure case final failure?) throw failure;
    return const User(
      id: 'user',
      username: 'user',
      email: 'user@example.test',
      role: 'user',
    );
  }

  @override
  Future<bool> checkHealth() async => true;

  @override
  Future<void> logout({ApiAuthSnapshot? authSnapshot}) async {
    logoutEntered?.complete();
    await releaseLogout?.future;
    if (logoutFailure case final failure?) throw failure;
  }
}

final class _Storage extends Mock implements OptimizedStorageService {
  @override
  Future<bool> getReviewerMode() async => false;
  /// The sign-out's clear, as storage's live path makes it: the marker set,
  /// the account in use cleared unless a newer session owns it (through
  /// [clearActiveAccountAuthDataIf], which each test stubs), and the marker
  /// cleared unless that threw.
  @override
  Future<SignOutSessionResult> signOutSession({
    required String? accountId,
    required String? token,
    required bool Function() newerSessionCommitted,
    required Future<bool> Function() markIncomplete,
    required Future<bool> Function() retireMarker,
    bool Function()? markerFound,
    String? serverId,
    Future<bool>? webViewPurge,
    bool byIdIfNotFound = true,
    NamedSignOut? named,
  }) async {
    await markIncomplete();
    try {
      final cleared = await clearActiveAccountAuthDataIf(
        canClear: () => !newerSessionCommitted(),
      );
      await retireMarker();
      return (inUse: cleared, token: token, error: null, othersWiped: const <Never>[]);
    } catch (error) {
      return (inUse: true, token: token, error: error, othersWiped: const <Never>[]);
    }
  }


  /// The crash recovery's clear, as storage makes it: every saved sign-in
  /// cleared ([clearAuthData], which each test stubs) while [canClear] says
  /// the marker is still set.
  @override
  Future<bool> clearAuthDataIf({
    required bool Function() canClear,
    Set<String>? Function()? whose,
  }) {
    if (!canClear()) return Future.value(false);
    return clearAuthData().then((_) => true);
  }
}

void _routeConditionalAuthClearToLegacyMock(_Storage storage) {
  when(
    () => storage.clearActiveAccountAuthDataIf(
      canClear: any(named: 'canClear'),
    ),
  ).thenAnswer((invocation) async {
    final canClear = invocation.namedArguments[#canClear] as bool Function();
    if (!canClear()) return false;
    await storage.clearAuthData();
    return true;
  });
}

final class _RecordingAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString('{}', 200);
  }

  @override
  void close({bool force = false}) {}
}

bool _hasCookieHeader(RequestOptions request) =>
    request.headers.keys.any((header) => header.toLowerCase() == 'cookie');

Future<void> _waitForAuthStatus(
  ProviderContainer container,
  AuthStatus expected,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    final state = container.read(authStateManagerProvider).asData?.value;
    if (state?.status == expected) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  check(container.read(authStateManagerProvider).requireValue.status)
      .equals(expected);
}
