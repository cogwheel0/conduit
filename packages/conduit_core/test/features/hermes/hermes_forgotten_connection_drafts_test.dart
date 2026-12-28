import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _alpha = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _beta = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

String _address(String id) => 'https://${id[0]}.example';
String _principal(String id) =>
    '${id.substring(0, 8)}-0000-4000-8000-000000000000';

/// Where New Chat keeps what is unsent for the connection [id].
String _newChat(String id) {
  final identity = HermesLocalDocumentTrustStore.connectionIdentity(
    endpointIdentity: HermesConfig.connectionEndpoint(_address(id))!,
    principalId: _principal(id),
  );
  return 'new:hermes:$identity:';
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDown(PreferencesStore.debugReset);

  for (final (how, forget) in [
    ('deleted', (HermesConfigController c) => c.deleteConnection(_alpha)),
    (
      'given another address',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: 'https://two.example',
      ),
    ),
  ]) {
    test('what New Chat holds for a connection that is $how goes from the open '
        'account too', () async {
      final (:container, :account, device: _) = await start();
      final drafts = ComposerDraftStore(account);
      for (final id in [_alpha, _beta]) {
        await drafts.save(_newChat(id), '', 'Half a thought');
      }
      await forget(container.read(hermesConfigProvider.notifier));
      check(await drafts.read(_newChat(_alpha), '')).isNull();
      check(await drafts.read(_newChat(_beta), '')).equals('Half a thought');
    });
  }

  test('an account opened after a connection was deleted keeps nothing of it, '
      'and takes nothing of it into New Chat', () async {
    final (:container, :account, device: _) = await start();
    // Kept while the account was open last.
    const gone = 'new:hermes:0f0f:';
    for (final scope in [gone, _newChat(_beta)]) {
      await _keep(account, scope, 'Kept for $scope');
    }
    // A page that opens asks where its draft is, and reads it: neither starts
    // that, so a clock that stands still here holds up nobody.
    await container.read(activeServerProvider.future);
    final draft = fakeAsync(
      (_) => newChatDraftOfAnyModel(container.read, folderId: null),
    );
    check(await draft.store!.read(draft.scope, '')).isNull();
    check(await _scopes(account)).deepEquals({gone, _newChat(_beta)});

    check(await _newChatOfAnyModel(container))
        .equals('Kept for ${_newChat(_beta)}');
    check(await _scopes(account)).deepEquals({'new:'});
  });

  for (final (how, spoil) in [
    ('a connection can\'t be read', (List rows) => (rows.last as Map).remove('id')),
    (
      'a connection has no address for the moment',
      (List rows) => (rows.last as Map)['base_url'] = '',
    ),
  ]) {
    test('while $how, nothing is taken for gone', () async {
      final (:container, :account, device: _) = await start();
      final saved =
          jsonDecode(PreferencesStore.getString(PreferenceKeys.hermesConnections)!)
              as Map;
      spoil(saved['connections'] as List);
      await PreferencesStore.putChecked(
        PreferenceKeys.hermesConnections,
        jsonEncode(saved),
      );
      await _keep(account, _newChat(_beta), 'Half a thought');
      check(await _newChatOfAnyModel(container)).equals('Half a thought');
    });
  }

  test('one storage that fails keeps nothing of a deleted connection in the '
      'other, which takes nothing more of it', () async {
    final (:container, :account, :device) = await start();
    final scope = _newChat(_alpha);
    await _keep(account, scope, 'Half a thought');
    final store = HermesCopiedHistoryStore(device, account: () => account);
    await device.customStatement(
      'DROP TABLE ${device.composerItems.actualTableName}',
    );
    await check(store.forgetConnection(scope.split(':')[2])).throws<Object>();
    check(await _scopes(account)).isEmpty();
    // Deleting can fail here too: its words are not New Chat's all the same.
    await account.customStatement(
      "INSERT INTO composer_drafts (scope, chat_id, content, updated_at) "
      "VALUES ('$scope', '', 'Left behind', 1)",
    );
    check(await _newChatOfAnyModel(container)).isNull();
  });

  for (final (how, away, back) in [
    (
      'address',
      (HermesConfigController c) =>
          c.saveConnection(connectionId: _alpha, baseUrl: 'https://two.example'),
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
      ),
    ),
    (
      'profile',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        desktopProfile: 'work',
      ),
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        desktopProfile: 'default',
      ),
    ),
    (
      'mode',
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        mode: HermesBackendMode.desktopGateway,
      ),
      (HermesConfigController c) => c.saveConnection(
        connectionId: _alpha,
        baseUrl: _address(_alpha),
        mode: HermesBackendMode.responsesApi,
      ),
    ),
  ]) {
    test('a connection whose $how was changed and changed back keeps what is '
        'unsent', () async {
      final (:container, :account, :device) = await start();
      final config = container.read(hermesConfigProvider.notifier);
      String identity() => HermesConfigController.connectionIdentityFor(
        container
            .read(hermesConnectionsProvider)
            .singleWhere((profile) => profile.id == _alpha),
      )!;
      final before = identity();
      await away(config);
      await back(config);
      // Another one each time: what was kept under the first is out of reach.
      check(identity()).not((it) => it.equals(before));

      for (final (database, scope, chat) in [
        (account, 'new:hermes:${identity()}:', ''),
        (device, 'hermes:${identity()}', 'local:hermes_s1'),
      ]) {
        final drafts = ComposerDraftStore(database);
        await drafts.save(scope, chat, 'Half a thought');
        await drafts.saveItems(scope, chat, ['{}']);
        await database.composerRecordingsDao.create(
          id: scope,
          scope: scope,
          chatId: chat,
          createdAt: 1,
        );
        check(await drafts.read(scope, chat)).equals('Half a thought');
        check(await drafts.readItems(scope, chat)).deepEquals(['{}']);
        check(
          await database.composerRecordingsDao.savedIds(scope, chat),
        ).deepEquals([scope]);
      }
    });
  }
}

/// What this account's New Chat holds, as the Mac's reads it for any model.
Future<String?> _newChatOfAnyModel(ProviderContainer container) async {
  await container.read(activeServerProvider.future);
  final draft = newChatDraftOfAnyModel(container.read, folderId: null);
  await bringHermesNewChatDrafts(draft, atWrite: () {});
  return draft.store!.read(draft.scope, '');
}

/// The app with two connections, the first in use, and an account's chats.
Future<({ProviderContainer container, AppDatabase account, AppDatabase device})>
start() async {
  PreferencesStore.debugOverride(
    InMemoryKeyValueStore(<String, Object?>{
      PreferenceKeys.hermesEnabled: true,
      PreferenceKeys.hermesConnections: HermesConnectionsDocument(
        connections: [
          for (final id in [_alpha, _beta])
            HermesConnectionProfile(
              id: id,
              name: id[0],
              baseUrl: _address(id),
              documentTrustPrincipalId: _principal(id),
            ),
        ],
      ).encode(),
      PreferenceKeys.hermesActiveConnectionId: _alpha,
    }),
  );
  final [device, account] = [
    for (var i = 0; i < 2; i++) AppDatabase(NativeDatabase.memory()),
  ];
  addTearDown(device.close);
  addTearDown(account.close);
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(
        InMemorySecureKeyValueStore({'hermes_api_key_v1:$_alpha': 'key'}),
      ),
      directLocalDatabaseProvider.overrideWithValue(device),
      appDatabaseProvider.overrideWithValue(account),
      activeServerProvider.overrideWith((_) async => null),
      currentUserProvider2.overrideWithValue(null),
      primaryAccountKindProvider.overrideWithValue(
        PrimaryAccountKind.openWebUi,
      ),
    ],
  );
  addTearDown(container.dispose);
  container.read(hermesConfigProvider);
  while (container.read(hermesSecretsLoadingProvider)) {
    await Future<void>.delayed(Duration.zero);
  }
  return (container: container, account: account, device: device);
}

Future<void> _keep(AppDatabase database, String scope, String words) async {
  await ComposerDraftStore(database).save(scope, '', words);
  await database.composerItemsDao.replace(scope, '', ['{}']);
}

/// The scopes with words or files in [database].
Future<Set<String>> _scopes(AppDatabase database) async => {
  for (final row in await database.select(database.composerDrafts).get())
    row.scope,
  for (final row in await database.select(database.composerItems).get())
    row.scope,
};
