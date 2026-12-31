@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/database/database_provider.dart'
    show
        appDatabaseProvider,
        directLocalDatabaseProvider,
        openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/database/daos/sent_words.dart' show SentWords;
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart'
    show ComposerDraftStore;
import 'package:conduit_core/features/chat/composer/draft_model.dart'
    show storedModel;
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/persistence/persistence_keys.dart';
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
import 'package:conduit_core/providers/storage_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';

/// Whose an account's storage is, written down only once [_until] is over: it doesn't
/// open before.
final class _HeldOwners implements OpenWebUiAccountOwnerMarkerStore {
  const _HeldOwners(this._until);

  final Future<void> _until;
  static const _kept = PreferencesOpenWebUiAccountOwnerMarkerStore();

  @override
  OpenWebUiAccountOwnerMarker? read(String serverId) => _kept.read(serverId);

  @override
  Future<void> write(String serverId, OpenWebUiAccountOwnerMarker marker) async {
    await _until;
    await _kept.write(serverId, marker);
  }

  @override
  Future<void> remove(String serverId) => _kept.remove(serverId);
}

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
        'ben@example.com': (id: 'user-ben', name: 'Ben', password: 'pw-ben'),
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

  /// Signs in, to a server [added] before or a new one, and returns the account's
  /// id once its storage is open.
  Future<String> signIn(CoreRuntime runtime, {bool added = false}) async {
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    if (!added) {
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Lab', url: owui.url),
          force: true,
        ),
      );
    }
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

  Future<void> addProvider(CoreRuntime runtime) =>
      DirectService(runtime.container).save(
        const DirectConnectionEdit(
          name: 'Kiln',
          kind: DirectKind.openai,
          baseUrl: 'http://127.0.0.1:9',
          manualModelIds: ['kiln-model'],
        ),
      );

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

  for (final providerFirst in [true, false]) {
    test(
      'is kept on this device beside a server nobody has signed in to, '
      '${providerFirst ? 'added after' : 'left for'} a provider',
      () async {
        final (first, before) = await start();
        final accounts = AccountsService(first.container, events: EventBus());
        addTearDown(accounts.dispose);
        Future<void> addServer() => accounts.add(
          AddAccount(
            server: ServerDraft(name: 'Lab', url: owui.url),
            force: true,
          ),
        );
        if (providerFirst) {
          await addProvider(first);
          await before.save(const DraftSave(text: 'High tide?'));
          await addServer();
          await accounts.cancelAdd();
          check((await before.get(const DraftRef())).text)
              .equals('High tide?');
        } else {
          await addServer();
          await addProvider(first);
        }
        final lab = (await accounts.list()).activeAccountId;
        check(lab).isNotNull();
        final saved = await before.save(
          DraftSave(text: 'High tide, or low?', account: lab),
        );
        check(saved.stored).isTrue();
        // The window stores nothing while it can't be told whose drafts these are.
        final here = (await before.get(const DraftRef())).keptIn;
        check(here).isNotNull();
        await first.dispose();

        final (next, drafts) = await start();
        final again = await drafts.get(const DraftRef());
        check((again.text, again.keptIn)).equals(('High tide, or low?', here));
        final device = ComposerDraftStore(
          next.container.read(directLocalDatabaseProvider),
        );
        check(await device.read('new:', '')).equals('High tide, or low?');

        // Whoever signs in there starts with an empty box.
        await signIn(next, added: true);
        final theirs = await drafts.get(const DraftRef());
        check(theirs.text).isEmpty();
        check(theirs.keptIn).isNotNull().not((it) => it.equals(here!));
      },
    );
  }

  test(
    'is not stored elsewhere after a restart with a session that ran out, '
    'also where an older version left no name',
    () async {
      final (first, before) = await start();
      final ada = await signIn(first);
      await before.save(DraftSave(text: 'High tide?', account: ada));
      owui
        ..revokeSessions()
        ..changePassword('ada@example.com', 'pw-ada-new');
      await first.dispose();
      final (second, _) = await start();
      await until(
        second.container,
        authStateManagerProvider,
        (auth) => auth.value?.status == AuthStatus.credentialError,
      );
      await second.dispose();

      for (final named in [true, false]) {
        if (!named) {
          await preferences.remove(PreferenceKeys.openWebUiAccountSummaries);
        }
        final (next, drafts) = await start();
        await check(
          drafts.save(DraftSave(text: 'Low tide?', account: ada)),
        ).throws<RpcError>();
        await check(drafts.get(const DraftRef())).throws<RpcError>();
        final device = ComposerDraftStore(
          next.container.read(directLocalDatabaseProvider),
        );
        check(await device.read('new:', '')).isNull();
        await next.dispose();
      }
    },
  );

  // The first owner marker could not be written, so nothing says who signed in.
  test('is not stored elsewhere for an account with a saved session that '
      'nobody is known of', () async {
    final (first, before) = await start();
    final ada = await signIn(first);
    await before.save(DraftSave(text: 'High tide?', account: ada));
    await first.container
        .read(optimizedStorageServiceProvider)
        .saveLocalUser(null);
    await first.dispose();
    for (final key in preferences.keys) {
      if (key == PreferenceKeys.openWebUiAccountSummaries ||
          key.startsWith(PreferenceKeys.openWebUiAccountOwnerPrefix)) {
        await preferences.remove(key);
      }
    }
    await owui.close();

    final (next, drafts) = await start();
    await next.container.setOnline(false);
    await until(
      next.container,
      authStateManagerProvider,
      (auth) => auth.value?.status == AuthStatus.unauthenticated,
    );
    check(
      await next.container
          .read(optimizedStorageServiceProvider)
          .accountIdsWithSession(),
    ).contains(ada);
    await check(
      drafts.save(DraftSave(text: 'Low tide?', account: ada)),
    ).throws<RpcError>();
    await check(drafts.get(const DraftRef())).throws<RpcError>();
    final device = ComposerDraftStore(
      next.container.read(directLocalDatabaseProvider),
    );
    check(await device.read('new:', '')).isNull();
  });

  group('In the demo', () {
    Future<void> demo(CoreRuntime runtime, {required bool on}) {
      final auth = AuthService(runtime.container);
      addTearDown(auth.dispose);
      return auth.setReviewerMode(enabled: on);
    }

    /// What this Mac keeps for New Chat.
    Future<String?> onDevice(CoreRuntime runtime) => ComposerDraftStore(
      runtime.container.read(directLocalDatabaseProvider),
    ).read('new:', '');

    for (final server in [false, true]) {
      test(
        'each box has its words while the app runs, and nothing is stored'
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
          await drafts.save(DraftSave(text: 'High tide?', account: account));
          await drafts.save(
            DraftSave(chatId: 'demo-conv-1', text: 'And low?', account: account),
          );
          Future<String> of(String? chatId) async =>
              (await drafts.get(DraftRef(chatId: chatId))).text;
          check(await of(null)).equals('High tide?');
          check(await of('demo-conv-1')).equals('And low?');
          check(await onDevice(runtime)).isNull();

          // An existing chat's box is the same whichever folder a window names.
          final named = await drafts.get(
            const DraftRef(chatId: 'demo-conv-1', folderId: 'kilns'),
          );
          check(named.text).equals('And low?');

          // Sent, they are out of their box.
          await drafts.keepSent(
            const SendTurn(text: 'High tide?', fromDraft: true),
          );
          check(await of(null)).equals('');
          check(await of('demo-conv-1')).equals('And low?');

          // Left for nothing, nobody else gets them, nor does the next demo.
          await drafts.save(DraftSave(text: 'High tide?', account: account));
          await demo(runtime, on: false);
          await pumpEventQueue();
          check(await onDevice(runtime)).isNull();
          if (!server) check(await of(null)).equals('');
          await demo(runtime, on: true);
          check(await of(null)).equals('');
          check(await of('demo-conv-1')).equals('');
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
        check(saved.text).equals('High tide?');
        check((await drafts.get(const DraftRef())).text).equals('High tide?');
      },
    );

    for (final (after, typed, left) in [
      ('', 'And low?', ''),
      (', with a model provider added', '', ''),
      // Untouched since, too.
      (', with a model provider added', 'And low?', 'And low?'),
    ]) {
      test('a message sent there is not back after a restart$after, and what was '
          'typed${typed.isEmpty ? ' (nothing)' : ''} is '
          '${left.isEmpty ? 'gone' : 'stored'}', () async {
        final (first, before) = await start();
        await demo(first, on: true);
        final model = (await first.container.read(modelsProvider.future)).first;
        await before.save(const DraftSave(text: 'High tide?'));
        await before.keepSent(
          SendTurn(text: 'High tide?', model: model.id, fromDraft: true),
        );
        if (typed.isNotEmpty) await before.save(DraftSave(text: typed));
        final provider = after.isNotEmpty;
        if (provider) {
          await addProvider(first);
          await pumpEventQueue();
        }
        await first.dispose();

        final (next, drafts) = await start();
        await until(
          next.container,
          reviewerModeProvider,
          (on) => on == !provider,
        );
        check((await drafts.get(const DraftRef())).text).equals(left);
        await demo(next, on: false);
        check((await drafts.get(const DraftRef())).text).equals(left);
      });
    }

    test('what was typed is the account\'s that is added from there, once it has '
        'signed in', () async {
      final (first, before) = await start();
      await demo(first, on: true);
      await before.save(const DraftSave(text: 'High tide?'));
      await signIn(first);
      await pumpEventQueue();
      check(await onDevice(first)).isNull();
      await first.dispose();

      final (_, drafts) = await start();
      check((await drafts.get(const DraftRef())).text).equals('High tide?');
    });

    for (final other in [false, true]) {
      test('what was typed is for the account added from there'
          '${other ? ', not for one that signs in before it' : ''}', () async {
        final (runtime, drafts) = await start();
        final app = runtime.container;
        await demo(runtime, on: true);
        await drafts.save(const DraftSave(text: 'High tide?'));
        final accounts = AccountsService(app, events: EventBus());
        addTearDown(accounts.dispose);
        final auth = AuthService(app);
        addTearDown(auth.dispose);
        Future<String> add(String name) async => (await accounts.add(
          AddAccount(server: ServerDraft(name: name, url: owui.url), force: true),
        )).accounts.activeAccountId!;
        Future<void> comesIn(String id, String who) async {
          await auth.loginWithPassword(
            PasswordLogin(username: '$who@example.com', password: 'pw-$who'),
          );
          await until(
            app,
            openWebUiCertifiedDatabaseServerProvider,
            (server) => server == id,
          );
          await pumpEventQueue();
        }

        final ada = await add('Lab');
        if (other) {
          await comesIn(await add('Kiln'), 'ben');
          check((await drafts.get(const DraftRef())).text).equals('');
          check(await onDevice(runtime)).isNull();
          return;
        }
        // Something else has the chats meanwhile, and none of the words.
        await addProvider(runtime);
        await pumpEventQueue();
        check(await onDevice(runtime)).isNull();
        await comesIn(ada, 'ada');
        check((await drafts.get(const DraftRef())).text).equals('High tide?');
      });
    }

    test('what was typed is stored for a model provider, also beside a server '
        'nobody signed in to', () async {
      final (runtime, drafts) = await start();
      final accounts = AccountsService(runtime.container, events: EventBus());
      addTearDown(accounts.dispose);
      await accounts.add(
        AddAccount(server: ServerDraft(name: 'Lab', url: owui.url), force: true),
      );
      await demo(runtime, on: true);
      await drafts.save(const DraftSave(text: 'High tide?'));
      await addProvider(runtime);
      await pumpEventQueue();
      check(await onDevice(runtime)).equals('High tide?');
    });

    test('what is typed back in the demo while its words are stored stays', () async {
      final (runtime, drafts) = await start();
      await demo(runtime, on: true);
      await drafts.save(const DraftSave(text: 'High tide?'));
      // The device's storage is busy, so the write waits.
      final written = Completer<void>();
      final device = runtime.container.read(directLocalDatabaseProvider);
      final busy = device.transaction(() => written.future);
      await addProvider(runtime);
      await pumpEventQueue();

      await demo(runtime, on: true);
      await drafts.save(const DraftSave(text: 'And low?'));
      written.complete();
      await busy;
      while (await onDevice(runtime) == null) {
        await pumpEventQueue();
      }
      check((await drafts.get(const DraftRef())).text).equals('And low?');
    });

    for (final saved in [false, true]) {
      test('what was typed is in the box of the account added from there as it '
          'signs in, before its storage is open'
          '${saved ? ', also beside a model provider that is off' : ''}', () async {
        final opens = Completer<void>();
        final (runtime, drafts) = await start([
          openWebUiAccountOwnerMarkerStoreProvider.overrideWithValue(
            _HeldOwners(opens.future),
          ),
        ]);
        addTearDown(() => opens.isCompleted ? null : opens.complete());
        final app = runtime.container;
        if (saved) {
          await addProvider(runtime);
          final provider = app
              .read(directConnectionProfilesProvider)
              .requireValue
              .single;
          await app
              .read(directConnectionProfilesProvider.notifier)
              .setEnabled(provider.id, false);
        }
        await demo(runtime, on: true);
        await drafts.save(const DraftSave(text: 'High tide?'));
        final accounts = AccountsService(app, events: EventBus());
        addTearDown(accounts.dispose);
        final auth = AuthService(app);
        addTearDown(auth.dispose);
        await accounts.add(
          AddAccount(server: ServerDraft(name: 'Lab', url: owui.url), force: true),
        );
        await auth.loginWithPassword(
          const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
        );
        await pumpEventQueue();
        check((await drafts.get(const DraftRef())).text).equals('High tide?');
        check(app.read(appDatabaseProvider)).isNull();

        opens.complete();
        await until(app, appDatabaseProvider, (database) => database != null);
        await pumpEventQueue();
        check((await drafts.get(const DraftRef())).text).equals('High tide?');
        // Theirs, from now on: written over, they don't come back.
        await drafts.save(const DraftSave(text: 'Low tide?'));
        check((await drafts.get(const DraftRef())).text).equals('Low tide?');
      });
    }

    test('what was typed is there again as the account added is given up', () async {
      final (runtime, drafts) = await start();
      await demo(runtime, on: true);
      await drafts.save(const DraftSave(text: 'High tide?'));
      final accounts = AccountsService(runtime.container, events: EventBus());
      addTearDown(accounts.dispose);
      final added = await accounts.add(
        AddAccount(server: ServerDraft(name: 'Lab', url: owui.url), force: true),
      );
      await accounts.remove(
        AccountRef(accountId: added.accounts.activeAccountId!),
      );
      check(runtime.container.read(reviewerModeProvider)).isTrue();
      check((await drafts.get(const DraftRef())).text).equals('High tide?');
      check(await onDevice(runtime)).isNull();
    });
  });

  test('a message is back, though its model is named as one of the demo', () async {
    final (first, _) = await start();
    const model = Model(id: 'demo/gemma-2-mini', name: 'Gemma');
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
    await first.dispose();
    final (_, drafts) = await start();
    check((await drafts.get(const DraftRef())).text).equals('High tide?');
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
