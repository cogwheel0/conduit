@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/database_provider.dart'
    show directLocalDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/database/daos/sent_words.dart' show SentWords;
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart'
    show ComposerDraftStore;
import 'package:conduit_core/features/chat/composer/draft_model.dart'
    show storedModel;
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show modelsProvider, reviewerModeProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show libreChatAuthNavigationStateProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';

/// How the account's server is as the app starts anew.
enum _Server { reached, noNetwork, gone, badGateway, answersLate }

/// The draft of a new chat of an account that is signed in, as the app starts.
void main() {
  late Directory data;
  late InMemorySecureKeyValueStore secrets;
  late InMemoryKeyValueStore preferences;
  late FakeOwuiAuthServer owui;

  setUp(() async {
    data = Directory.systemTemp.createTempSync('draft-at-start');
    addTearDown(() => data.deleteSync(recursive: true));
    secrets = InMemorySecureKeyValueStore();
    preferences = InMemoryKeyValueStore();
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
  });

  Future<(CoreRuntime, DraftsService)> start([
    List<Override> also = const [],
  ]) async {
    final runtime = await startTestCore(
      data,
      secureStore: secrets,
      preferences: preferences,
      overrides: [onlineIsTheTests, ...also],
    );
    addTearDown(runtime.dispose);
    final items = DraftItemsService(runtime.container);
    addTearDown(items.dispose);
    return (
      runtime,
      DraftsService(
        runtime.container,
        temporary: TemporaryChats(),
        windowsPickModels: true,
        items: items,
      ),
    );
  }

  /// Signs in, and returns the account's id once its storage is open.
  Future<String> signIn(CoreRuntime runtime) async {
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    await until(
      runtime.container,
      openWebUiCertifiedDatabaseServerProvider,
      (server) => server == id,
    );
    return id;
  }

  for (final server in _Server.values) {
    test('is there, and stored, with its server ${server.name}', () async {
      final (first, before) = await start();
      final ada = await signIn(first);
      await before.save(DraftSave(text: 'High tide?', account: ada));
      await first.dispose();

      final answers = Completer<void>();
      switch (server) {
        case _Server.reached || _Server.noNetwork:
          break;
        case _Server.gone:
          await owui.close();
        case _Server.badGateway:
          owui.gatewayStatus = HttpStatus.badGateway;
        case _Server.answersLate:
          owui.hold = answers.future;
          addTearDown(() {
            if (!answers.isCompleted) answers.complete();
          });
      }
      final (next, drafts) = await start();
      if (server == _Server.noNetwork) await next.container.setOnline(false);

      check((await drafts.get(const DraftRef())).text).equals('High tide?');
      await drafts.save(DraftSave(text: 'High tide, or low?', account: ada));
      check((await drafts.get(const DraftRef())).text)
          .equals('High tide, or low?');
    });
  }

  test(
    'is not stored elsewhere as the session is refused right after the start, '
    'and is there again once the same person has signed in',
    () async {
      final (first, before) = await start();
      final ada = await signIn(first);
      await before.save(DraftSave(text: 'High tide?', account: ada));
      await first.dispose();
      owui
        ..revokeSessions()
        ..changePassword('ada@example.com', 'pw-ada-new');

      final (next, drafts) = await start();
      final app = next.container;
      final newer = DraftSave(text: 'High tide, or low?', account: ada);
      Future<void> refused() async =>
          check(drafts.save(newer)).throws<RpcError>();
      // Before anything is known of the session, and once it is refused.
      await refused();
      await until(
        app,
        authStateManagerProvider,
        (auth) => auth.value?.status == AuthStatus.credentialError,
      );
      await refused();
      await check(drafts.get(const DraftRef())).throws<RpcError>();
      final device = ComposerDraftStore(app.read(directLocalDatabaseProvider));
      check(await device.read('new:', '')).isNull();

      final auth = AuthService(app);
      addTearDown(auth.dispose);
      await auth.loginWithPassword(
        const PasswordLogin(
          username: 'ada@example.com',
          password: 'pw-ada-new',
        ),
      );
      await until(
        app,
        openWebUiCertifiedDatabaseServerProvider,
        (server) => server == ada,
      );
      check((await drafts.get(const DraftRef())).text).equals('High tide?');
      await drafts.save(newer);
      check((await drafts.get(const DraftRef())).text)
          .equals('High tide, or low?');
    },
  );

  group('In the demo', () {
    Future<void> demo(CoreRuntime runtime, {required bool on}) {
      final auth = AuthService(runtime.container);
      addTearDown(auth.dispose);
      return auth.setReviewerMode(enabled: on);
    }

    Future<void> addProvider(CoreRuntime runtime) =>
        DirectService(runtime.container).save(
          const DirectConnectionEdit(
            name: 'Kiln',
            kind: DirectKind.openai,
            baseUrl: 'http://127.0.0.1:9',
            manualModelIds: ['kiln-model'],
          ),
        );

    for (final server in [false, true]) {
      test(
        'it is the window\'s alone'
        '${server ? ', also beside a server nobody signed in to' : ''}',
        () async {
          final (runtime, drafts) = await start();
          String? account;
          if (server) {
            final accounts = AccountsService(
              runtime.container,
              events: EventBus(),
            );
            addTearDown(accounts.dispose);
            final added = await accounts.add(
              AddAccount(
                server: ServerDraft(name: 'Lab', url: owui.url),
                force: true,
              ),
            );
            account = added.accounts.activeAccountId!;
          }
          await demo(runtime, on: true);
          final saved = await drafts.save(
            DraftSave(text: 'High tide?', account: account),
          );
          check((saved.text, saved.stored)).equals(('High tide?', false));
          check((await drafts.get(const DraftRef())).stored).isFalse();
        },
      );
    }

    test(
      'it waits for no LibreChat account whose storage is still to be opened',
      () async {
        final (runtime, drafts) = await start([
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatAuthNavigationStateProvider.overrideWithValue(
            AuthNavigationState.loading,
          ),
        ]);
        await demo(runtime, on: true);
        final saved = await drafts.save(const DraftSave(text: 'High tide?'));
        check((saved.text, saved.stored)).equals(('High tide?', false));
        check((await drafts.get(const DraftRef())).stored).isFalse();
      },
    );

    // Sent by an earlier version, that is, as this one no longer keeps it.
    for (final earlier in [false, true]) {
      for (final provider in [false, true]) {
        test(
          'nothing typed or sent is there after a restart'
          '${provider ? ', nor with a model provider since' : ''}'
          '${earlier ? ', nor what an earlier version kept of a message' : ''}',
          () async {
            final (first, before) = await start();
            await demo(first, on: true);
            final model = (await first.container.read(modelsProvider.future))
                .first;
            if (earlier) {
              await ComposerDraftStore(
                first.container.read(directLocalDatabaseProvider),
              ).sending(
                const Uuid().v4(),
                'new:',
                '',
                const SentWords('High tide?', plain: true),
                withItems: true,
                model: storedModel(first.container.read, model, usual: true),
              );
            } else {
              await before.save(const DraftSave(text: 'High tide?'));
              // Its chat is stored nowhere: nobody ever says that it is safe.
              await before.keepSent(
                SendTurn(text: 'High tide?', model: model.id),
              );
              await before.save(const DraftSave(text: 'And low?'));
            }
            if (provider) await addProvider(first);
            await first.dispose();

            final (next, drafts) = await start();
            await until(
              next.container,
              reviewerModeProvider,
              (on) => on == !provider,
            );
            check((await drafts.get(const DraftRef())).text).equals('');
            await demo(next, on: false);
            check((await drafts.get(const DraftRef())).text).equals('');
          },
        );
      }
    }
  });
}

/// Once [ok] holds for what [provider] says.
Future<void> until<T>(
  ProviderContainer container,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = container.listen(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}
