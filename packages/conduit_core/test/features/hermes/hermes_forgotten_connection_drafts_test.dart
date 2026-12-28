import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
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
    ],
  );
  addTearDown(container.dispose);
  container.read(hermesConfigProvider);
  while (container.read(hermesSecretsLoadingProvider)) {
    await Future<void>.delayed(Duration.zero);
  }
  return (container: container, account: account, device: device);
}
