@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/demo_mode.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The message box of a phone.
final class _Box implements ComposerDraftInput {
  void Function()? _changed;
  String text = '';

  void type(String words) {
    text = words;
    _changed?.call();
  }

  @override
  String snapshotDraft() => text;

  @override
  bool restoreDraft(String snapshot) {
    text = snapshot;
    return true;
  }

  @override
  void replacePlainText(String words) => text = words;

  @override
  void addListener(void Function() listener) => _changed = listener;

  @override
  void removeListener(void Function() listener) => _changed = null;
}

/// The ways out of the demo that the phones take: over the core's switcher, with no
/// service between.
void main() {
  late ProviderContainer container;
  late AuthService auth;
  late _Box shown;
  late FakeOwuiAuthServer owui;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('demo-way-out');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    container = runtime.container;
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    auth = AuthService(container);
    addTearDown(auth.dispose);
  });

  bool inDemo() => container.read(reviewerModeProvider);

  PrimaryAccountSwitcher switcher() =>
      container.read(primaryAccountSwitcherProvider);

  Future<List<String>> accounts() async => [
    for (final account in await container.read(
      openWebUiAccountsProvider.future,
    ))
      '${account.id}${account.isActive ? ' in use' : ''}'
          '${account.hasSession ? ', signed in' : ''}',
  ];

  Future<bool> begin(String id, {bool Function()? canCommit}) =>
      switcher().selectUnauthenticatedOpenWebUi(
        ServerConfig(id: id, name: id, url: owui.url),
        canCommit: canCommit,
      );

  Future<void> signIn() async {
    final signedIn = await container
        .read(authActionsProvider)
        .login('ada@example.com', 'pw-ada');
    check(signedIn).isTrue();
    await pumpEventQueue();
  }

  /// An account that was there before the demo, and is known to be somebody's:
  /// whose it is is stored a moment after the sign-in.
  Future<void> withStudio() async {
    await begin('studio');
    final known = Completer<void>();
    final accountsRead = container.listen(openWebUiAccountsProvider, (_, next) {
      final studio = next.value?.where((it) => it.id == 'studio').firstOrNull;
      if (studio?.account.userId != null && !known.isCompleted) {
        known.complete();
      }
    });
    await signIn();
    await known.future;
    accountsRead.close();
    check(await accounts()).deepEquals(['studio in use, signed in']);
  }

  Future<void> enterDemo() => switchDemo(container, on: true);

  test('a sign-in begun in it ends it, and Back from there leads back into it, '
      'with nothing of that account kept', () async {
    await enterDemo();
    check(await begin('harbour')).isTrue();
    check(inDemo()).isFalse();
    check(addedFromDemo(container)).equals('harbour');

    check(await giveUpForDemo(container)).isTrue();
    check(inDemo()).isTrue();
    check(await accounts()).isEmpty();
    check(await giveUpForDemo(container)).isFalse();
  });

  for (final beside in [false, true]) {
    for (final pageGoes in [false, true]) {
      test('words typed in it and its chats are there again after a sign-in was '
          'given up, ${beside ? 'at the server of the account beside it' : 'with '
          'no account beside it'}, ${pageGoes ? 'the chat page gone meanwhile' : 'the '
          'chat page still there'}', () async {
        if (beside) await withStudio();
        await enterDemo();
        container.listen(conversationsProvider, (_, _) {});
        // The chat page's box, while the page is there.
        void Function() page() {
          final box = shown = _Box();
          final binding = ComposerDraftBinding(
            box,
            boxes: container.read(messageBoxesProvider),
            onFailure: (_, _) {},
          );
          final draft = container.listen(
            composerDraftContextProvider,
            (_, next) => unawaited(binding.bind(next)),
            fireImmediately: true,
          );
          return () {
            draft.close();
            unawaited(binding.dispose());
          };
        }

        Future<List<(String, DateTime)>> chats() async => [
          for (final chat in await container.read(conversationsProvider.future))
            (chat.id, chat.createdAt),
        ];
        var leaves = page();
        await pumpEventQueue(times: 200);
        shown.type('Keep these words');
        await pumpEventQueue(times: 200);
        final before = await chats();
        check(before).isNotEmpty();

        // "Continue" with a server that is saved, as the page to add an account does.
        container
            .read(accountAdditionOriginProvider.notifier)
            .begin(container.read(primaryAccountProvider));
        if (pageGoes) leaves();
        await begin('harbour');
        await pumpEventQueue(times: 200);
        check(inDemo()).isFalse();

        // Back.
        check(await giveUpForDemo(container)).isTrue();
        if (pageGoes) leaves = page();
        await pumpEventQueue(times: 200);
        check(inDemo()).isTrue();
        check(shown.text).equals('Keep these words');
        check(await chats()).deepEquals(before);

        // Those of a demo that is signed out of go with it.
        if (pageGoes) leaves();
        await switchDemo(container, on: false);
        await pumpEventQueue(times: 200);
        await enterDemo();
        if (pageGoes) leaves = page();
        await pumpEventQueue(times: 200);
        check(shown.text).equals('');
        check((await chats()).single.$2).isGreaterThan(before.last.$2);
        leaves();
      });
    }
  }

  test('a cancel that a sign-in overtakes keeps the account and its session',
      () async {
    await enterDemo();
    await begin('harbour');
    await signIn();
    // Cancel had looked for a session before it came.
    check(await switcher().dropPendingOpenWebUi('harbour')).isFalse();
    // Storage decides it under the lock that a sign-in is stored under.
    final storage = container.read(optimizedStorageServiceProvider);
    check(await storage.removePendingAccount('harbour', thenActivate: null))
        .isNull();
    check(await accounts()).deepEquals(['harbour in use, signed in']);
  });

  test('once signed in, there is no way back into it', () async {
    await enterDemo();
    await begin('harbour');
    await signIn();
    check(inDemo()).isFalse();
    check(addedFromDemo(container)).isNull();
    check(await accounts()).deepEquals(['harbour in use, signed in']);
  });

  test('a sign-in that could not begin leaves it on', () async {
    await enterDemo();
    check(await begin('harbour', canCommit: () => false)).isFalse();
    check(inDemo()).isTrue();
    check(addedFromDemo(container)).isNull();
    check(await accounts()).isEmpty();
  });

  test('beside an account whose session is over, another one given up leads '
      'back into it, with that account as it was', () async {
    await withStudio();
    await container.read(optimizedStorageServiceProvider).deleteAuthToken();
    container.invalidate(openWebUiAccountsProvider);
    check(await accounts()).deepEquals(['studio in use']);
    await enterDemo();
    container
        .read(accountAdditionOriginProvider.notifier)
        .begin(container.read(primaryAccountProvider));
    await begin('harbour');
    check(await accounts()).deepEquals(['studio', 'harbour in use']);

    check(await giveUpForDemo(container)).isTrue();
    check(inDemo()).isTrue();
    check(container.read(accountAdditionOriginProvider)).isNull();
    check(await accounts()).deepEquals(['studio in use']);
  });

  for (final (before, added) in [
    (PreferredBackend.direct, PreferredBackend.hermes),
    (PreferredBackend.hermes, PreferredBackend.direct),
    (PreferredBackend.unset, PreferredBackend.hermes),
    (PreferredBackend.unset, PreferredBackend.direct),
  ]) {
    test('beside ${before.name} in charge, ${added.name} added from it takes '
        'the chats from nobody', () async {
      if (before == PreferredBackend.direct) {
        await container
            .read(directConnectionProfilesProvider.notifier)
            .upsert(
              DirectConnectionProfile(
                id: 'kiosk',
                name: 'Kiosk',
                adapterKey: 'openai-compatible',
                baseUrl: 'https://kiosk.example/v1',
              ),
              secretsConfirmedForNewOrigin: true,
            );
      } else if (before == PreferredBackend.hermes) {
        final hermes = container.read(hermesConfigProvider.notifier);
        await hermes.saveConnection(
          baseUrl: 'https://hermes.example',
          apiKeyChanged: true,
          apiKey: 'key',
        );
        await hermes.setEnabled(true);
      }
      await switcher().chooseBackend(before);
      await enterDemo();

      await endDemoForConnection(container, added);
      check(inDemo()).isFalse();
      check(container.read(preferredBackendProvider))
          .equals(before == PreferredBackend.unset ? added : before);
    });
  }

  group('beside an account that was there before,', () {
    setUp(() async {
      await withStudio();
      await enterDemo();
    });

    test('it is left with that account as it was', () async {
      await switchDemo(container, on: false);
      await pumpEventQueue();
      check(await accounts()).deepEquals(['studio in use, signed in']);
      check((await auth.status()).isAuthenticated).isTrue();
    });

    test('one there is not left with nobody named to take over', () async {
      container
          .read(accountAdditionOriginProvider.notifier)
          .begin(container.read(primaryAccountProvider));
      await begin('harbour');
      final storage = container.read(optimizedStorageServiceProvider);
      check(await storage.removePendingAccount('harbour', thenActivate: null))
          .isNull();
      check(await accounts()).deepEquals(['studio, signed in', 'harbour in use']);
    });

    test('another account added and given up leads back into it, with that '
        'account as it was', () async {
      container
          .read(accountAdditionOriginProvider.notifier)
          .begin(container.read(primaryAccountProvider));
      await begin('harbour');
      check(inDemo()).isFalse();
      check(await giveUpForDemo(container)).isTrue();
      check(inDemo()).isTrue();
      check(await accounts()).deepEquals(['studio in use, signed in']);
    });

    test('taking that account into use ends it', () async {
      final result = await switcher().useOpenWebUi('studio');
      check(result).equals(PrimarySwitchResult.done);
      check(inDemo()).isFalse();
      check(await accounts()).deepEquals(['studio in use, signed in']);
    });

    test('an account that is not there leaves it on', () async {
      final result = await switcher().useOpenWebUi('gone');
      check(result).equals(PrimarySwitchResult.unknownAccount);
      check(inDemo()).isTrue();
    });

    test('a model provider ends it and joins that account', () async {
      await endDemoForConnection(container, PreferredBackend.direct);
      check(inDemo()).isFalse();
      check(container.read(preferredBackendProvider))
          .equals(PreferredBackend.owui);
    });
  });

  test('with no account a model provider ends it and has the chats', () async {
    await enterDemo();
    await endDemoForConnection(container, PreferredBackend.direct);
    check(inDemo()).isFalse();
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.direct);
  });
}
