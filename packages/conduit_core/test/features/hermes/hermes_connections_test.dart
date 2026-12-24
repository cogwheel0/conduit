import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_cookie_registry.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show selectedModelProvider;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _a = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _b = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const _c = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
const _legacyPrincipal = '12345678-1234-4234-8234-123456789012';

void main() {
  setUp(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  group('migration', () {
    void seedLegacyPreferences() {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(<String, Object?>{
          PreferenceKeys.hermesEnabled: true,
          PreferenceKeys.hermesBaseUrl: 'https://legacy.example/v1',
          PreferenceKeys.hermesBackendMode:
              HermesBackendMode.desktopGateway.name,
          PreferenceKeys.hermesDesktopAuthKind:
              HermesDesktopAuthKind.nativePkce.name,
          PreferenceKeys.hermesDesktopProfile: 'work',
          PreferenceKeys.hermesAllowSelfSignedCertificates: true,
          PreferenceKeys.hermesLocalDocumentTrustPrincipal: _legacyPrincipal,
        }),
      );
    }

    Map<String, String> legacySecrets() => <String, String>{
      'hermes_api_key_v1': 'legacy-key',
      'hermes_session_key_v1': 'legacy-memory',
      'hermes_desktop_credentials_v1':
          '{"legacy_token":"legacy-token","access_headers":{}}',
    };

    test(
      'moves the single connection into the first saved connection',
      () async {
        seedLegacyPreferences();
        final secrets = _Secrets(legacySecrets());
        final container = await _ready(secrets);
        addTearDown(container.dispose);

        final config = container.read(hermesConfigProvider);
        final id = config.connectionId!;
        check(HermesConnectionProfile.isValidId(id)).isTrue();
        check(config.name).equals(kHermesDefaultConnectionName);
        check(config.baseUrl).equals('https://legacy.example/v1');
        check(config.mode).equals(HermesBackendMode.desktopGateway);
        check(config.desktopAuthKind).equals(HermesDesktopAuthKind.nativePkce);
        check(config.desktopProfile).equals('work');
        check(config.allowSelfSignedCertificates).isTrue();
        check(config.apiKey).equals('legacy-key');
        check(config.sessionKey).equals('legacy-memory');
        check(config.desktopCredentials?.legacyToken).equals('legacy-token');

        final document = HermesConnectionStore.readDocument()!;
        final profile = document.connections.single;
        check(profile.id).equals(id);
        check(profile.nameSource).equals(HermesConnectionNameSource.derived);
        // Existing mixed-chat bindings and document trust stay valid.
        check(profile.documentTrustPrincipalId).equals(_legacyPrincipal);
        check(
          container
              .read(hermesConfigProvider.notifier)
              .documentTrustPrincipalId(),
        ).equals(_legacyPrincipal);
        check(document.legacySecretsOwner).isNull();
        check(HermesConnectionStore.readActiveId()).equals(id);
        for (final key in HermesConnectionStore.legacyKeys) {
          check(PreferencesStore.containsKey(key)).isFalse();
        }
        check(PreferencesStore.getBool(PreferenceKeys.hermesEnabled))
            .equals(true);

        check(await secrets.read(key: 'hermes_api_key_v1:$id'))
            .equals('legacy-key');
        check(await secrets.read(key: 'hermes_session_key_v1:$id'))
            .equals('legacy-memory');
        check(await secrets.read(key: 'hermes_desktop_credentials_v1:$id'))
            .isNotNull();
        for (final key in legacySecrets().keys) {
          check(await secrets.read(key: key)).isNull();
        }

        // A restart reads the saved connection instead of migrating again.
        final restarted = await _ready(secrets);
        addTearDown(restarted.dispose);
        check(restarted.read(hermesConfigProvider).connectionId).equals(id);
        check(restarted.read(hermesConfigProvider).apiKey).equals('legacy-key');
        check(restarted.read(hermesConnectionsProvider)).length.equals(1);
      },
    );

    // The single connection was in use over plain HTTP before connections
    // asked, so it keeps working, like a saved connection from then.
    test('keeps a plain HTTP connection working', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(<String, Object?>{
          PreferenceKeys.hermesEnabled: true,
          PreferenceKeys.hermesBaseUrl: 'http://192.168.1.20:8642/v1',
          PreferenceKeys.hermesLocalDocumentTrustPrincipal: _legacyPrincipal,
        }),
      );
      final secrets = _Secrets(legacySecrets());
      final container = await _ready(secrets);
      addTearDown(container.dispose);

      const origin = 'http://192.168.1.20:8642';
      check(
        container.read(hermesConfigProvider).plainHttpConsentOrigin,
      ).equals(origin);
      check(
        HermesConnectionStore.readDocument()!
            .connections
            .single
            .plainHttpConsentOrigin,
      ).equals(origin);
      final restarted = await _ready(secrets);
      addTearDown(restarted.dispose);
      check(
        restarted.read(hermesConfigProvider),
      ).has((config) => config.mayUsePlainHttp, 'mayUsePlainHttp').isTrue();
    });

    test('keeps a server URL longer than a new one may be', () async {
      final longUrl = 'https://legacy.example/${'a' * 2100}';
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(<String, Object?>{
          PreferenceKeys.hermesEnabled: true,
          PreferenceKeys.hermesBaseUrl: longUrl,
        }),
      );
      final secrets = _Secrets({'hermes_api_key_v1': 'legacy-key'});
      final container = await _ready(secrets);
      addTearDown(container.dispose);
      check(container.read(hermesConfigProvider).baseUrl).equals(longUrl);

      // A restart reads it back from the saved connection.
      final restarted = await _ready(secrets);
      addTearDown(restarted.dispose);
      check(restarted.read(hermesConfigProvider).baseUrl).equals(longUrl);
      check(
        HermesConnectionStore.readDocument()!.connections.single.baseUrl,
      ).equals(longUrl);
    });

    test(
      'a failed secret copy keeps the legacy key and retries on the next load',
      () async {
        seedLegacyPreferences();
        final secrets = _Secrets(legacySecrets())
          ..failWritePrefixes.add('hermes_session_key_v1:');
        final container = await _ready(secrets);
        addTearDown(container.dispose);
        final id = container.read(hermesConfigProvider).connectionId!;

        check(container.read(hermesSecretsErrorProvider)).isNotNull();
        // The API key moved before the failure; the session key did not.
        check(await secrets.read(key: 'hermes_api_key_v1:$id'))
            .equals('legacy-key');
        check(await secrets.read(key: 'hermes_api_key_v1')).isNull();
        check(await secrets.read(key: 'hermes_session_key_v1'))
            .equals('legacy-memory');
        check(await secrets.read(key: 'hermes_session_key_v1:$id')).isNull();
        check(HermesConnectionStore.readDocument()!.legacySecretsOwner)
            .equals(id);
        // Mutations stay blocked while legacy secrets are half-moved.
        await check(
          container
              .read(hermesConfigProvider.notifier)
              .saveConnection(baseUrl: 'https://legacy.example/v1'),
        ).throws<StateError>();

        await container.read(hermesConfigProvider.notifier).retrySecrets();

        check(container.read(hermesSecretsErrorProvider)).isNull();
        check(container.read(hermesConfigProvider).sessionKey)
            .equals('legacy-memory');
        check(await secrets.read(key: 'hermes_session_key_v1:$id'))
            .equals('legacy-memory');
        check(await secrets.read(key: 'hermes_session_key_v1')).isNull();
        check(HermesConnectionStore.readDocument()!.legacySecretsOwner)
            .isNull();
      },
    );

    test('an unverifiable copy never deletes the legacy secret', () async {
      seedLegacyPreferences();
      final secrets = _Secrets(legacySecrets())
        ..dropWritePrefixes.add('hermes_api_key_v1:');
      final container = await _ready(secrets);
      addTearDown(container.dispose);

      check(container.read(hermesSecretsErrorProvider)).isNotNull();
      check(await secrets.read(key: 'hermes_api_key_v1')).equals('legacy-key');

      // The next load, with storage behaving, finishes the move.
      secrets.dropWritePrefixes.clear();
      final restarted = await _ready(secrets);
      addTearDown(restarted.dispose);
      final id = restarted.read(hermesConfigProvider).connectionId!;
      check(restarted.read(hermesSecretsErrorProvider)).isNull();
      check(restarted.read(hermesConfigProvider).apiKey).equals('legacy-key');
      check(await secrets.read(key: 'hermes_api_key_v1:$id'))
          .equals('legacy-key');
      check(await secrets.read(key: 'hermes_api_key_v1')).isNull();
    });

    test('an app-data wipe waits for a secret copy in flight', () async {
      seedLegacyPreferences();
      final secrets = _Secrets(legacySecrets());
      final apiKeyRead = Completer<void>();
      secrets.heldReads['hermes_api_key_v1'] = apiKeyRead.future;
      final container = ProviderContainer(
        overrides: [secureStorageProvider.overrideWithValue(secrets)],
      );
      addTearDown(container.dispose);
      container.read(hermesConfigProvider);
      await pumpEventQueue();

      var blocked = false;
      final barrier = container
          .read(hermesConfigProvider.notifier)
          .blockMutationsForAppDataClear()
          .then((_) => blocked = true);
      await pumpEventQueue();
      check(blocked).isFalse();

      apiKeyRead.complete();
      await barrier;
      // The copy stopped at its next write rather than racing the wipe.
      check(
        (await secrets.readAll()).keys,
      ).not((it) => it.any((key) => key.startsWith('hermes_api_key_v1:')));
      await secrets.deleteAll();
      await pumpEventQueue();
      check(await secrets.readAll()).isEmpty();
    });

    test(
      'a lone legacy trust principal does not create a connection',
      () async {
        PreferencesStore.debugOverride(
          InMemoryKeyValueStore(<String, Object?>{
            PreferenceKeys.hermesLocalDocumentTrustPrincipal: _legacyPrincipal,
          }),
        );
        final container = await _ready(_Secrets());
        addTearDown(container.dispose);

        check(container.read(hermesConfigProvider).connectionId).isNull();
        check(container.read(hermesConnectionsProvider)).isEmpty();
        check(HermesConnectionStore.readDocument()).isNull();
      },
    );
  });

  group('switching', () {
    test(
      'cancels runs, bumps the generation, and releases the session',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example'),
          _profile(_b, 'Beta', 'https://beta.example'),
        ], active: _a);
        final secrets = _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_api_key_v1:$_b': 'beta-key',
        });
        final container = await _ready(secrets);
        addTearDown(container.dispose);
        container
            .read(hermesActiveSessionProvider.notifier)
            .set('alpha-session');
        container
            .read(selectedModelProvider.notifier)
            .set(hermesSyntheticModel(name: 'Alpha'));
        final run = container
            .read(hermesRunRegistryProvider)
            .registerPending(
              legacyHermesRunKey('alpha-run'),
              onCancelled: () {},
            );
        final generation = container.read(hermesConnectionGenerationProvider);

        await container
            .read(hermesConfigProvider.notifier)
            .setActiveConnection(_b);

        check(run.isCancelled).isTrue();
        check(container.read(hermesConnectionGenerationProvider))
            .isGreaterThan(generation);
        check(container.read(hermesActiveSessionProvider)).isNull();
        final config = container.read(hermesConfigProvider);
        check(config.connectionId).equals(_b);
        check(config.name).equals('Beta');
        check(config.baseUrl).equals('https://beta.example');
        check(config.apiKey).equals('beta-key');
        check(container.read(hermesActiveConnectionIdProvider)).equals(_b);
        check(container.read(hermesActiveConnectionNameProvider))
            .equals('Beta');
        check(container.read(selectedModelProvider)?.name).equals('Beta');
        check(HermesConnectionStore.readActiveId()).equals(_b);
        final beta = container
            .read(hermesConnectionsProvider)
            .singleWhere((profile) => profile.id == _b);
        check(beta.lastUsedAt).isNotNull();
        check(
          container
              .read(hermesConfigProvider.notifier)
              .documentTrustPrincipalId(),
        ).equals(_principalFor(_b));
      },
    );

    for (final wanted in [true, false]) {
      test(
        'keeps the current connection when '
        '${wanted ? 'the target secrets are unreadable' : 'no longer wanted '
                  'once they are read'}',
        () async {
          _seedConnections([
            _profile(_a, 'Alpha', 'https://alpha.example'),
            _profile(_b, 'Beta', 'https://beta.example'),
          ], active: _a);
          final secrets = _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'});
          final container = await _ready(secrets);
          addTearDown(container.dispose);
          final run = container
              .read(hermesRunRegistryProvider)
              .registerPending(
                legacyHermesRunKey('alpha-run'),
                onCancelled: () {},
              );
          final controller = container.read(hermesConfigProvider.notifier);
          if (wanted) {
            secrets.failReadPrefixes.add('hermes_api_key_v1:$_b');
            await check(controller.setActiveConnection(_b)).throws<StateError>();
          } else {
            await controller.setActiveConnection(_b, wanted: () => false);
          }

          check(run.isCancelled).isFalse();
          check(container.read(hermesConfigProvider).connectionId).equals(_a);
          check(container.read(hermesConfigProvider).apiKey).equals('alpha-key');
          check(HermesConnectionStore.readActiveId()).equals(_a);
        },
      );
    }
  });

  group('deleting', () {
    test(
      'the active connection activates the most recently used one',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example'),
          _profile(
            _b,
            'Beta',
            'https://beta.example',
            lastUsedAt: DateTime.utc(2025),
          ),
          _profile(
            _c,
            'Gamma',
            'https://gamma.example',
            lastUsedAt: DateTime.utc(2026),
          ),
        ], active: _a);
        final secrets = _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_session_key_v1:$_a': 'alpha-memory',
          'hermes_api_key_v1:$_b': 'beta-key',
          'hermes_api_key_v1:$_c': 'gamma-key',
        });
        final database = AppDatabase(NativeDatabase.memory());
        addTearDown(database.close);
        final container = await _ready(secrets, database: database);
        addTearDown(container.dispose);
        final alphaIdentity = _identityFor(_a, 'https://alpha.example');
        final betaIdentity = _identityFor(_b, 'https://beta.example');
        await _rememberDocumentTrust(alphaIdentity);
        await _rememberDocumentTrust(betaIdentity);
        await _rememberSessionBinding(alphaIdentity);
        final copiedHistory = container.read(hermesCopiedHistoryStoreProvider);
        for (final identity in [alphaIdentity, betaIdentity]) {
          await copiedHistory.save(
            connectionIdentity: identity,
            sessionId: 'copy',
            messages: const [
              <String, dynamic>{'role': 'user', 'content': 'Tide tables'},
            ],
          );
        }
        final run = container
            .read(hermesRunRegistryProvider)
            .registerPending(
              legacyHermesRunKey('alpha-run'),
              onCancelled: () {},
            );
        final generation = container.read(hermesConnectionGenerationProvider);
        final controller = container.read(hermesConfigProvider.notifier);

        await controller.deleteConnection(_a);

        check(run.isCancelled).isTrue();
        check(container.read(hermesConnectionGenerationProvider))
            .isGreaterThan(generation);
        final config = container.read(hermesConfigProvider);
        check(config.connectionId).equals(_c);
        check(config.apiKey).equals('gamma-key');
        check(HermesConnectionStore.readActiveId()).equals(_c);
        check(
          container
              .read(hermesConnectionsProvider)
              .map((profile) => profile.id),
        ).deepEquals([_b, _c]);
        check(await secrets.read(key: 'hermes_api_key_v1:$_a')).isNull();
        check(await secrets.read(key: 'hermes_session_key_v1:$_a')).isNull();
        check(
          HermesLocalDocumentTrustStore.trustedDocumentKeys(
            connectionIdentity: alphaIdentity,
            sessionId: 'session',
          ),
        ).isEmpty();
        check(
          HermesLocalDocumentTrustStore.trustedDocumentKeys(
            connectionIdentity: betaIdentity,
            sessionId: 'session',
          ),
        ).isNotEmpty();
        check(_sessionBindingTrusted(alphaIdentity)).isFalse();
        check(
          await copiedHistory.load(
            connectionIdentity: alphaIdentity,
            sessionId: 'copy',
          ),
        ).isNull();
        check(
          await copiedHistory.load(
            connectionIdentity: betaIdentity,
            sessionId: 'copy',
          ),
        ).isNotNull();

        await controller.deleteConnection(_c);
        check(container.read(hermesConfigProvider).connectionId).equals(_b);

        await controller.deleteConnection(_b);
        final empty = container.read(hermesConfigProvider);
        check(empty.connectionId).isNull();
        check(empty.baseUrl).isEmpty();
        check(empty.isUsable).isFalse();
        check(container.read(hermesApiServiceProvider)).isNull();
        check(HermesConnectionStore.readActiveId()).isNull();
        check(container.read(hermesConnectionsProvider)).isEmpty();
      },
    );

    test('a failed delete keeps the connection active', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_api_key_v1:$_b': 'beta-key',
      });
      final container = await _ready(secrets);
      addTearDown(container.dispose);
      PreferencesStore.debugOverride(
        PreferencesStore.instance,
        writeInterceptor: (_, key, _) async =>
            key == PreferenceKeys.hermesConnections ? false : null,
      );

      await check(
        container.read(hermesConfigProvider.notifier).deleteConnection(_a),
      ).throws<StateError>();

      check(container.read(hermesConfigProvider).connectionId).equals(_a);
      check(HermesConnectionStore.readActiveId()).equals(_a);
      check(container.read(hermesConnectionsProvider)).length.equals(2);
      check(await secrets.read(key: 'hermes_api_key_v1:$_a'))
          .equals('alpha-key');
    });

    test('the host hears of a delete while the key still works', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_api_key_v1:$_b': 'beta-key',
      });
      final heard = <(String, String?)>[];
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(secrets),
          hostHermesConnectionRemovingProvider.overrideWithValue((id) async {
            heard.add((id, await secrets.read(key: 'hermes_api_key_v1:$id')));
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(hermesConfigProvider);
      for (
        var i = 0;
        i < 100 && container.read(hermesSecretsLoadingProvider);
        i++
      ) {
        await Future<void>.delayed(Duration.zero);
      }

      await container.read(hermesConfigProvider.notifier).deleteConnection(_b);
      await container
          .read(hermesConfigProvider.notifier)
          .deleteConnection('dddddddd-dddd-4ddd-8ddd-dddddddddddd');

      check(heard).deepEquals([(_b, 'beta-key')]);
      check(await secrets.read(key: 'hermes_api_key_v1:$_b')).isNull();
    });

    test('a delete whose list cannot be saved keeps the dashboard sign-in',
        () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_api_key_v1:$_b': 'beta-key',
      });
      final cookies = _RecordingCookieJar();
      final container = await _ready(secrets, cookies: cookies);
      addTearDown(container.dispose);
      PreferencesStore.debugOverride(
        PreferencesStore.instance,
        writeInterceptor: (_, key, _) async =>
            key == PreferenceKeys.hermesConnections ? false : null,
      );

      await check(
        container.read(hermesConfigProvider.notifier).deleteConnection(_a),
      ).throws<StateError>();

      // Kept, and still signed in to its dashboard.
      check(cookies.clearedOrigins).isEmpty();
      check(container.read(hermesConfigProvider).connectionId).equals(_a);
      check(container.read(hermesConnectionsProvider)).length.equals(2);
    });

    test('a delete whose dashboard sign-in cannot be cleared keeps the active '
        'connection', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_api_key_v1:$_b': 'beta-key',
      });
      final cookies = _RecordingCookieJar(clears: false);
      final container = await _ready(secrets, cookies: cookies);
      addTearDown(container.dispose);

      await check(
        container.read(hermesConfigProvider.notifier).deleteConnection(_a),
      ).throws<StateError>();

      check(cookies.clearedOrigins).deepEquals(['https://alpha.example']);
      check(container.read(hermesConfigProvider).connectionId).equals(_a);
      check(HermesConnectionStore.readActiveId()).equals(_a);
      check(
        container.read(hermesConnectionsProvider).map((profile) => profile.id),
      ).deepEquals([_a, _b]);
      check(await secrets.read(key: 'hermes_api_key_v1:$_a'))
          .equals('alpha-key');
    });

    test('a delete that can neither clear the dashboard sign-in nor put the '
        'connection back moves off it', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_api_key_v1:$_b': 'beta-key',
      });
      final cookies = _RecordingCookieJar(clears: false);
      final container = await _ready(secrets, cookies: cookies);
      addTearDown(container.dispose);
      // The list without Alpha is saved; saving Alpha back into it fails.
      var listWrites = 0;
      PreferencesStore.debugOverride(
        PreferencesStore.instance,
        writeInterceptor: (_, key, _) async =>
            key == PreferenceKeys.hermesConnections && ++listWrites > 1
            ? false
            : null,
      );

      await check(
        container.read(hermesConfigProvider.notifier).deleteConnection(_a),
      ).throws<StateError>();

      check(container.read(hermesConfigProvider).connectionId).equals(_b);
      check(container.read(hermesConfigProvider).apiKey).equals('beta-key');
      check(HermesConnectionStore.readActiveId()).equals(_b);
      check(
        container.read(hermesConnectionsProvider).map((profile) => profile.id),
      ).deepEquals([_b]);
      check(await secrets.read(key: 'hermes_api_key_v1:$_a')).isNull();
    });

    test(
      'clears dashboard cookies only when no connection shares the origin',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://shared.example/one'),
          _profile(_b, 'Beta', 'https://shared.example/two'),
        ], active: _a);
        final cookies = _RecordingCookieJar();
        final container = await _ready(_Secrets(), cookies: cookies);
        addTearDown(container.dispose);
        final controller = container.read(hermesConfigProvider.notifier);

        await controller.deleteConnection(_b);
        check(cookies.clearedOrigins).isEmpty();

        await controller.deleteConnection(_a);
        check(cookies.clearedOrigins)
            .deepEquals(['https://shared.example/one']);
      },
    );

    test(
      'keeps pending decisions from before the upgrade while a connection '
      'shares their origin',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://shared.example/one'),
          _profile(_b, 'Beta', 'https://shared.example/two'),
        ], active: _a);
        final container = await _ready(_Secrets());
        addTearDown(container.dispose);
        final controller = container.read(hermesConfigProvider.notifier);
        // Written before saved connections existed, so it has no id.
        await HermesPendingDecisionStore.upsert(
          origin: 'https://shared.example:443',
          storedSessionId: 'stored-1',
          runtimeId: 'runtime-1',
          requestId: 'request-1',
          kind: HermesPendingDesktopDecisionKind.approval,
        );
        Future<int> pending() async =>
            (await HermesPendingDecisionStore.forSession(
              origin: 'https://shared.example:443',
              storedSessionId: 'stored-1',
            )).length;

        await controller.deleteConnection(_b);
        check(await pending()).equals(1);

        await controller.deleteConnection(_a);
        check(await pending()).equals(0);
      },
    );

    test(
      'an edit moving off a shared origin keeps its pending decisions from '
      'before the upgrade',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://shared.example/one'),
          _profile(_b, 'Beta', 'https://shared.example/two'),
        ], active: _a);
        final container = await _ready(
          _Secrets({
            'hermes_api_key_v1:$_a': 'alpha-key',
            'hermes_api_key_v1:$_b': 'beta-key',
          }),
          cookies: _RecordingCookieJar(),
        );
        addTearDown(container.dispose);
        final controller = container.read(hermesConfigProvider.notifier);
        // Written before saved connections existed, so it has no id.
        await HermesPendingDecisionStore.upsert(
          origin: 'https://shared.example:443',
          storedSessionId: 'stored-1',
          runtimeId: 'runtime-1',
          requestId: 'request-1',
          kind: HermesPendingDesktopDecisionKind.approval,
        );
        Future<int> pending() async =>
            (await HermesPendingDecisionStore.forSession(
              origin: 'https://shared.example:443',
              storedSessionId: 'stored-1',
            )).length;

        await controller.saveConnection(
          connectionId: _b,
          baseUrl: 'https://beta.example',
        );
        check(await pending()).equals(1);

        await controller.saveConnection(
          connectionId: _a,
          baseUrl: 'https://alpha.example',
        );
        check(await pending()).equals(0);
      },
    );

    test('keeps a connection whose dashboard cookies stay set', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_api_key_v1:$_b': 'beta-key',
      });
      final cookies = _RecordingCookieJar(clears: false);
      final container = await _ready(secrets, cookies: cookies);
      addTearDown(container.dispose);

      await check(
        container.read(hermesConfigProvider.notifier).deleteConnection(_b),
      ).throws<StateError>();

      check(cookies.clearedOrigins).deepEquals(['https://beta.example']);
      check(
        container.read(hermesConnectionsProvider).map((profile) => profile.id),
      ).deepEquals([_a, _b]);
      check(await secrets.read(key: 'hermes_api_key_v1:$_b'))
          .equals('beta-key');
      check(container.read(hermesConfigProvider).connectionId).equals(_a);
    });

    test(
      'keeps dashboard cookies when the replacement cannot be read',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example'),
          _profile(_b, 'Beta', 'https://beta.example'),
        ], active: _a);
        final secrets = _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_api_key_v1:$_b': 'beta-key',
        });
        final cookies = _RecordingCookieJar();
        final container = await _ready(secrets, cookies: cookies);
        addTearDown(container.dispose);
        secrets.failReadPrefixes.add('hermes_api_key_v1:$_b');

        await check(
          container.read(hermesConfigProvider.notifier).deleteConnection(_a),
        ).throws<StateError>();

        check(cookies.clearedOrigins).isEmpty();
        check(container.read(hermesConfigProvider).connectionId).equals(_a);
        check(HermesConnectionStore.readActiveId()).equals(_a);
        check(
          container
              .read(hermesConnectionsProvider)
              .map((profile) => profile.id),
        ).deepEquals([_a, _b]);
        check(await secrets.read(key: 'hermes_api_key_v1:$_a'))
            .equals('alpha-key');
      },
    );
  });

  // The WebView held this gateway's dashboard session with no record of it
  // (a sign-in that reused it), so clearing the record left it signed in.
  group('a dashboard session the record lacks', () {
    const headers = {'CF-Access-Client-Id': 'synthetic-id'};
    final session = _cookie('hermes_session_at_aaaaaaaaaaaaaaaa');

    Map<String, String> secretsWithHeaders() => {
      'hermes_api_key_v1:$_a': 'alpha-key',
      'hermes_api_key_v1:$_b': 'beta-key',
      'hermes_desktop_credentials_v1:$_a': jsonEncode({
        'legacy_token': 'synthetic-token',
        'access_headers': headers,
      }),
    };

    test('a delete asks Hermes to sign it out before the record is cleared',
        () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example/v1'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _b);
      final log = <String>[];
      final container = await _ready(
        _Secrets(secretsWithHeaders()),
        cookies: _HeldCookieJar(log, held: {session}),
        signOut: ({required root, required accessHeaders}) async {
          log.add('sign out $root ${jsonEncode(accessHeaders)}');
          return true;
        },
      );
      addTearDown(container.dispose);

      await container.read(hermesConfigProvider.notifier).deleteConnection(_a);

      check(log).deepEquals([
        'sign out https://alpha.example ${jsonEncode(headers)}',
        'clear https://alpha.example/v1',
      ]);
      check(container.read(hermesConnectionsProvider)).length.equals(1);
    });

    test('a session on record is cleared from the record alone', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _b);
      await HermesDashboardCookieRegistry.record(
        'https://alpha.example',
        identities: {session},
      );
      final log = <String>[];
      final container = await _ready(
        _Secrets(secretsWithHeaders()),
        cookies: _HeldCookieJar(log, held: {session, _cookie('token')}),
        signOut: ({required root, required accessHeaders}) async {
          log.add('sign out $root');
          return true;
        },
      );
      addTearDown(container.dispose);

      await container.read(hermesConfigProvider.notifier).deleteConnection(_a);

      check(log).deepEquals(['clear https://alpha.example']);
    });

    test('a sign-out Hermes cannot answer still clears the record', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _b);
      final log = <String>[];
      final container = await _ready(
        _Secrets(secretsWithHeaders()),
        cookies: _HeldCookieJar(log, held: {session}),
        signOut: ({required root, required accessHeaders}) async {
          log.add('sign out $root');
          throw StateError('Hermes dashboard page left the dashboard.');
        },
      );
      addTearDown(container.dispose);

      await container.read(hermesConfigProvider.notifier).deleteConnection(_a);

      check(log).deepEquals([
        'sign out https://alpha.example',
        'clear https://alpha.example',
      ]);
      check(container.read(hermesConnectionsProvider)).length.equals(1);
    });

    // Sign Out logged the failure and reported success, so the credentials
    // went while the session could still open the dashboard.
    for (final (name, ends) in [
      ('refuses', () async => false),
      ('cannot be reached', () async => throw StateError('unreachable')),
    ]) {
      test('Sign Out that Hermes $name fails and keeps the credentials',
          () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example'),
        ], active: _a);
        final secrets = _Secrets(secretsWithHeaders());
        final log = <String>[];
        final container = await _ready(
          secrets,
          cookies: _HeldCookieJar(log, held: {session}),
          signOut: ({required root, required accessHeaders}) async {
            log.add('sign out $root');
            return ends();
          },
        );
        addTearDown(container.dispose);

        await check(
          container.read(hermesConfigProvider.notifier).signOutDesktop(),
        ).throws<StateError>();

        // The record's cookies still go; the rest waits for a retry.
        check(log).deepEquals([
          'sign out https://alpha.example',
          'clear https://alpha.example',
        ]);
        check(container.read(hermesConfigProvider).desktopCredentials)
            .isNotNull();
        check(await secrets.read(key: 'hermes_desktop_credentials_v1:$_a'))
            .isNotNull();
      });
    }

    test('an address change goes through when Hermes cannot sign out',
        () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _b);
      final log = <String>[];
      final container = await _ready(
        _Secrets(secretsWithHeaders()),
        cookies: _HeldCookieJar(log, held: {session}),
        signOut: ({required root, required accessHeaders}) async {
          log.add('sign out $root');
          return false;
        },
      );
      addTearDown(container.dispose);

      await container.read(hermesConfigProvider.notifier).saveConnection(
        connectionId: _a,
        baseUrl: 'https://alpha-two.example',
      );

      check(log).deepEquals([
        'sign out https://alpha.example',
        'clear https://alpha.example',
      ]);
      check(
        container
            .read(hermesConnectionsProvider)
            .singleWhere((profile) => profile.id == _a)
            .baseUrl,
      ).equals('https://alpha-two.example');
    });

    test('another gateway\'s session leaves a recorded Sign Out alone',
        () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      await HermesDashboardCookieRegistry.record(
        'https://alpha.example',
        identities: {session},
      );
      final log = <String>[];
      final container = await _ready(
        _Secrets(secretsWithHeaders()),
        cookies: _HeldCookieJar(
          log,
          held: {session, _cookie('hermes_session_rt_bbbbbbbbbbbbbbbb')},
        ),
        signOut: ({required root, required accessHeaders}) async {
          log.add('sign out $root');
          return false;
        },
      );
      addTearDown(container.dispose);

      await container.read(hermesConfigProvider.notifier).signOutDesktop();

      check(log).deepEquals(['clear https://alpha.example']);
      check(container.read(hermesConfigProvider).desktopCredentials).isNull();
    });

    test('Sign Out sends the connection\'s gateway headers', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final log = <String>[];
      final container = await _ready(
        _Secrets(secretsWithHeaders()),
        cookies: _HeldCookieJar(log, held: {session}),
        signOut: ({required root, required accessHeaders}) async {
          log.add('sign out $root ${jsonEncode(accessHeaders)}');
          return true;
        },
      );
      addTearDown(container.dispose);

      await container.read(hermesConfigProvider.notifier).signOutDesktop();

      check(log).deepEquals([
        'sign out https://alpha.example ${jsonEncode(headers)}',
        'clear https://alpha.example',
      ]);
    });
  });

  group('plain HTTP', () {
    const lan = 'http://192.168.1.20:8642/v1';
    const origin = 'http://192.168.1.20:8642';

    test('only plain HTTP to another device needs consent', () {
      check(HermesConfig.plainHttpOrigin(lan)).equals(origin);
      check(
        HermesConfig.plainHttpOrigin('http://hermes.lan/v1'),
      ).equals('http://hermes.lan:80');
      // Mapped, an address elsewhere is still elsewhere.
      check(
        HermesConfig.plainHttpOrigin('http://[::ffff:10.0.0.1]:8642'),
      ).isNotNull();
      for (final unasked in [
        'http://localhost:8642',
        'http://127.0.0.1:8642',
        'http://127.1.2.3',
        'http://[::1]:8642',
        'http://[::ffff:127.0.0.1]:8642',
        'https://192.168.1.20:8642',
        'not a url',
      ]) {
        check(because: unasked, HermesConfig.plainHttpOrigin(unasked)).isNull();
      }
      check(
        const HermesConfig(baseUrl: lan, plainHttpConsentOrigin: origin),
      ).has((config) => config.mayUsePlainHttp, 'mayUsePlainHttp').isTrue();
      check(
        const HermesConfig(baseUrl: 'http://192.168.1.21:8642/v1').copyWith(
          plainHttpConsentOrigin: origin,
        ),
      ).has((config) => config.mayUsePlainHttp, 'mayUsePlainHttp').isFalse();
    });

    // Connections were in use over plain HTTP before any asked: stopping
    // them now would break what the user set up.
    test('a connection saved before connections asked keeps working', () {
      final legacy = HermesConnectionProfile.fromJson({
        'id': _a,
        'name': 'Home',
        'base_url': lan,
        'document_trust_principal_id': _legacyPrincipal,
      })!;
      check(legacy.plainHttpConsentOrigin).equals(origin);
      check(
        HermesConnectionProfile.fromJson(
          legacy.toJson(),
        )!.plainHttpConsentOrigin,
      ).equals(origin);
      // Saved since, a row says whether it has consent.
      check(
        HermesConnectionProfile.fromJson({
          ...legacy.toJson(),
          'plain_http_consent_origin': null,
        })!.plainHttpConsentOrigin,
      ).isNull();
    });

    test('an unencrypted server is saved only with consent for it', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);

      await check(
        controller.createConnection(baseUrl: lan, apiKey: 'lan-key'),
      ).throws<HermesPlainHttpConsentRequired>();
      check(container.read(hermesConnectionsProvider)).length.equals(1);

      final id = await controller.createConnection(
        baseUrl: lan,
        apiKey: 'lan-key',
        plainHttpConsentOrigin: origin,
      );
      HermesConnectionProfile saved() => container
          .read(hermesConnectionsProvider)
          .singleWhere((profile) => profile.id == id);
      check(saved().plainHttpConsentOrigin).equals(origin);
      check(
        (await controller.savedConnectionConfig(id)).plainHttpConsentOrigin,
      ).equals(origin);

      // Another path on that server keeps it; another host asks again.
      await controller.saveConnection(
        connectionId: id,
        baseUrl: '$origin/custom/v1',
      );
      check(saved().plainHttpConsentOrigin).equals(origin);
      await check(
        controller.saveConnection(
          connectionId: id,
          baseUrl: 'http://192.168.1.21:8642/v1',
          apiKeyChanged: true,
          apiKey: 'lan-key',
        ),
      ).throws<HermesPlainHttpConsentRequired>();
      check(saved().baseUrl).equals('$origin/custom/v1');

      // Encrypted, or on this device, a connection needs none.
      await controller.saveConnection(
        connectionId: id,
        baseUrl: 'https://alpha-two.example',
        apiKeyChanged: true,
        apiKey: 'lan-key',
      );
      check(saved().plainHttpConsentOrigin).isNull();
      await controller.saveConnection(
        connectionId: id,
        baseUrl: 'http://127.0.0.1:8642/v1',
        apiKeyChanged: true,
        apiKey: 'lan-key',
      );
      check(saved().plainHttpConsentOrigin).isNull();
    });

    // Saves never store one, but a connection that reached storage another
    // way must not send its status, access headers and all, unasked.
    test('an active connection without consent gets no client', () async {
      _seedConnections([_profile(_a, 'Lab', lan)], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'lan-key'}),
      );
      addTearDown(container.dispose);
      check(container.read(hermesConfigProvider).isUsable).isTrue();

      check(container.read(hermesApiServiceProvider)).isNull();
      check(await container.read(hermesServerStatusProvider.future)).isEmpty();

      await container
          .read(hermesConfigProvider.notifier)
          .saveConnection(
            connectionId: _a,
            baseUrl: lan,
            plainHttpConsentOrigin: origin,
          );
      check(container.read(hermesApiServiceProvider)).isNotNull();
    });

    test('a draft is not probed unencrypted without consent', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      final gateway = container.read(hermesConnectionGatewayProvider);

      await check(
        gateway.probe(const HermesConfig(baseUrl: lan, apiKey: 'lan-key')),
      ).throws<HermesPlainHttpConsentRequired>();
      check(
        await gateway.suggestDisplayName(
          const HermesConfig(baseUrl: lan, apiKey: 'lan-key'),
        ),
      ).isNull();
    });
  });

  group('inactive connections', () {
    test('are created and edited without touching the runtime', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final secrets = _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'});
      final container = await _ready(secrets);
      addTearDown(container.dispose);
      container.read(hermesActiveSessionProvider.notifier).set('alpha-session');
      final run = container
          .read(hermesRunRegistryProvider)
          .registerPending(legacyHermesRunKey('alpha-run'), onCancelled: () {});
      final generation = container.read(hermesConnectionGenerationProvider);
      final controller = container.read(hermesConfigProvider.notifier);
      final before = container.read(hermesConfigProvider);

      final created = await controller.createConnection(
        baseUrl: 'https://beta.example',
        apiKey: 'beta-key',
      );
      final createdProfile = container
          .read(hermesConnectionsProvider)
          .singleWhere((profile) => profile.id == created);
      check(createdProfile.name).equals('beta.example');
      check(createdProfile.nameSource)
          .equals(HermesConnectionNameSource.derived);
      check(await secrets.read(key: 'hermes_api_key_v1:$created'))
          .equals('beta-key');

      await controller.saveConnection(
        connectionId: created,
        baseUrl: 'https://beta-two.example',
        name: 'Beta',
        apiKeyChanged: true,
        apiKey: 'beta-two-key',
      );
      final edited = container
          .read(hermesConnectionsProvider)
          .singleWhere((profile) => profile.id == created);
      check(edited.name).equals('Beta');
      check(edited.nameSource).equals(HermesConnectionNameSource.user);
      check(edited.baseUrl).equals('https://beta-two.example');
      check(edited.documentTrustPrincipalId)
          .not((it) => it.equals(createdProfile.documentTrustPrincipalId));
      check(await secrets.read(key: 'hermes_api_key_v1:$created'))
          .equals('beta-two-key');
      check((await controller.savedConnectionConfig(created)).apiKey)
          .equals('beta-two-key');

      check(container.read(hermesConfigProvider)).equals(before);
      check(run.isCancelled).isFalse();
      check(container.read(hermesActiveSessionProvider))
          .equals('alpha-session');
      check(container.read(hermesConnectionGenerationProvider))
          .equals(generation);
      check(HermesConnectionStore.readActiveId()).equals(_a);
    });

    // Copies saved under an edited connection's old address were left
    // behind, unreachable, and still pushed live copies out of the store.
    test('an address change drops copies saved under the old one', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final container = await _ready(
        _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_api_key_v1:$_b': 'beta-key',
        }),
        database: database,
      );
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);
      final alphaIdentity = _identityFor(_a, 'https://alpha.example');
      final betaIdentity = _identityFor(_b, 'https://beta.example');
      for (final identity in [alphaIdentity, betaIdentity]) {
        await _saveCopy(container, identity);
      }

      // A rename keeps the address and principal, and with them the copy.
      await controller.saveConnection(
        connectionId: _b,
        baseUrl: 'https://beta.example',
        name: 'Renamed',
      );
      check(await _hasCopy(container, betaIdentity)).isTrue();

      await controller.saveConnection(
        connectionId: _b,
        baseUrl: 'https://gamma.example',
        apiKeyChanged: true,
        apiKey: 'gamma-key',
      );

      check(await _hasCopy(container, betaIdentity)).isFalse();
      check(await _hasCopy(container, alphaIdentity)).isTrue();
      // An open that began before the edit saves nothing back.
      await _saveCopy(container, betaIdentity);
      check(await _hasCopy(container, betaIdentity)).isFalse();
    });

    test('an address change that is undone keeps its copies', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final container = await _ready(
        _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_api_key_v1:$_b': 'beta-key',
        }),
        // The old address's dashboard sign-in stays, so the edit is undone.
        cookies: _RecordingCookieJar(clears: false),
        database: database,
      );
      addTearDown(container.dispose);
      final betaIdentity = _identityFor(_b, 'https://beta.example');
      await _saveCopy(container, betaIdentity);

      await check(
        container
            .read(hermesConfigProvider.notifier)
            .saveConnection(
              connectionId: _b,
              baseUrl: 'https://gamma.example',
              apiKeyChanged: true,
              apiKey: 'gamma-key',
            ),
      ).throws<StateError>();

      check(
        container
            .read(hermesConnectionsProvider)
            .singleWhere((profile) => profile.id == _b)
            .baseUrl,
      ).equals('https://beta.example');
      check(await _hasCopy(container, betaIdentity)).isTrue();
    });

    test('a stale client cannot undo a token rotation', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example').copyWith(
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.nativePkce,
        ),
      ], active: _a);
      final secrets = _Secrets({
        'hermes_api_key_v1:$_a': 'alpha-key',
        'hermes_desktop_credentials_v1:$_b': jsonEncode(
          _nativeCredentials('refresh-0').toJson(),
        ),
      });
      final container = await _ready(secrets);
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);
      Future<String?> storedRefreshToken() async {
        final stored = await controller.savedConnectionConfig(_b);
        return stored.desktopCredentials?.nativeTokens?.refreshToken;
      }

      // Two temporary clients built from the same stored tokens.
      final beta = await controller.savedConnectionConfig(_b);
      final first = controller.credentialsWriterFor(beta);
      final second = controller.tokenAccessFor(beta);

      await first(_nativeCredentials('refresh-1'));
      // The second client's refresh token is spent; its sign-out after the
      // resulting 401 must not erase the rotated tokens.
      await check(
        second.write(HermesDesktopCredentials()),
      ).throws<StateError>();
      // Its own rotation is refused too, as one another client superseded:
      // nobody signed out.
      await check(
        second.write(_nativeCredentials('refresh-x')),
      ).throws<HermesTokenRotationSuperseded>();
      check(await storedRefreshToken()).equals('refresh-1');

      // The client that rotated keeps persisting its own rotations.
      await first(_nativeCredentials('refresh-2'));
      check(await storedRefreshToken()).equals('refresh-2');

      // Reading before it renews hands the second client the stored tokens,
      // so its renewal of those lands, and the first client's is superseded.
      check((await second.read())?.refreshToken).equals('refresh-2');
      await second.write(_nativeCredentials('refresh-3'));
      check(await storedRefreshToken()).equals('refresh-3');
      await check(
        first(_nativeCredentials('refresh-x')),
      ).throws<HermesTokenRotationSuperseded>();
    });

    test('clients of one connection take turns with its tokens', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example').copyWith(
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.nativePkce,
        ),
      ], active: _a);
      final container = await _ready(
        _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_desktop_credentials_v1:$_b': jsonEncode(
            _nativeCredentials('refresh-0').toJson(),
          ),
        }),
      );
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);
      final beta = await controller.savedConnectionConfig(_b);
      final alpha = await controller.savedConnectionConfig(_a);

      final renewing = Completer<void>();
      final firstRunning = Completer<void>();
      final first = controller.tokenAccessFor(beta).guard(() {
        firstRunning.complete();
        return renewing.future;
      });
      await firstRunning.future;
      var secondRan = false;
      final second = controller.tokenAccessFor(beta).guard(
        () async => secondRan = true,
      );
      // Another connection's guard runs while Beta's is held.
      await controller.tokenAccessFor(alpha).guard(() async {});

      check(secondRan).isFalse();
      renewing.complete();
      await Future.wait([first, second]);
      check(secondRan).isTrue();
    });

    // A client of the active connection refreshes its tokens; the server
    // has spent the old refresh token by the time the new ones land.
    for (final (change, leave)
        in <(String, Future<void> Function(HermesConfigController))>[
      ('a switch away', (controller) => controller.setActiveConnection(_b)),
      ('turning Hermes off', (controller) => controller.setEnabled(false)),
      // The tokens are the gateway's, kept across a profile change.
      (
        'a profile change',
        (controller) => controller.saveConnection(
          baseUrl: 'https://alpha.example',
          desktopProfile: 'work',
        ),
      ),
      // And across a change of route to the same gateway.
      (
        'a route change',
        (controller) => controller.saveConnection(
          baseUrl: 'https://alpha.example',
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ),
    ]) {
      test('a token rotation landing after $change is kept', () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example').copyWith(
            mode: HermesBackendMode.desktopGateway,
            desktopAuthKind: HermesDesktopAuthKind.nativePkce,
          ),
          _profile(_b, 'Beta', 'https://beta.example'),
        ], active: _a);
        final secrets = _Secrets({
          'hermes_desktop_credentials_v1:$_a': jsonEncode(
            _nativeCredentials('refresh-0').toJson(),
          ),
          'hermes_api_key_v1:$_b': 'beta-key',
        });
        final container = await _ready(secrets);
        addTearDown(container.dispose);
        final controller = container.read(hermesConfigProvider.notifier);
        final write = controller.credentialsWriterFor(
          container.read(hermesConfigProvider),
        );

        await leave(controller);
        await write(_nativeCredentials('refresh-1'));

        final stored = await controller.savedConnectionConfig(_a);
        check(
          stored.desktopCredentials?.nativeTokens?.refreshToken,
        ).equals('refresh-1');
      });
    }

    group('the live Desktop client', () {
      late ProviderContainer container;
      late HermesConfigController controller;

      setUp(() async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example').copyWith(
            mode: HermesBackendMode.desktopGateway,
            desktopAuthKind: HermesDesktopAuthKind.nativePkce,
          ),
          _profile(_b, 'Beta', 'https://beta.example'),
        ], active: _a);
        container = await _ready(
          _Secrets({
            'hermes_desktop_credentials_v1:$_a': jsonEncode(
              _nativeCredentials('refresh-0').toJson(),
            ),
            'hermes_api_key_v1:$_b': 'beta-key',
          }),
        );
        controller = container.read(hermesConfigProvider.notifier);
      });
      tearDown(() => container.dispose());

      HermesDesktopApiService live() =>
          container.read(hermesApiServiceProvider)! as HermesDesktopApiService;
      Future<String?> storedRefreshToken() async =>
          (await controller.savedConnectionConfig(
            _a,
          )).desktopCredentials?.nativeTokens?.refreshToken;

      test('takes the tokens another client rotated', () async {
        final before = live();
        await controller.credentialsWriterFor(
          container.read(hermesConfigProvider),
        )(_nativeCredentials('refresh-1'));
        await pumpEventQueue();

        final after = live();
        check(identical(after, before)).isFalse();
        check(
          after.config.desktopCredentials?.nativeTokens?.refreshToken,
        ).equals('refresh-1');
      });

      test('takes rotated tokens only once no reply is streaming', () async {
        final streaming = live();
        final registry = container.read(hermesRunRegistryProvider);
        final key = hermesRunKey(
          ownerConversationId: 'chat',
          assistantMessageId: 'reply',
        );
        final token = registry.registerPending(key, onCancelled: () {});

        await controller.credentialsWriterFor(
          container.read(hermesConfigProvider),
        )(_nativeCredentials('refresh-1'));
        await pumpEventQueue();
        // Closing it now would freeze the reply.
        check(identical(live(), streaming)).isTrue();

        registry.complete(key, cancelToken: token);
        await pumpEventQueue();
        final after = live();
        check(identical(after, streaming)).isFalse();
        check(
          after.config.desktopCredentials?.nativeTokens?.refreshToken,
        ).equals('refresh-1');
      });

      test('cannot erase the tokens another client rotated', () async {
        final stale = live();
        await controller.credentialsWriterFor(
          container.read(hermesConfigProvider),
        )(_nativeCredentials('refresh-1'));

        // Its own refresh with the spent token was refused; it signs out.
        await stale.onCredentialsChanged!(HermesDesktopCredentials());

        check(await storedRefreshToken()).equals('refresh-1');
      });

      test('a replaced client\'s rotation rebuilds the current one', () async {
        final retired = live();
        await controller.setEnabled(false);
        await controller.setEnabled(true);
        final current = live();
        check(identical(current, retired)).isFalse();

        await retired.onCredentialsChanged!(_nativeCredentials('refresh-1'));
        await pumpEventQueue();

        final rebuilt = live();
        check(identical(rebuilt, current)).isFalse();
        check(
          rebuilt.config.desktopCredentials?.nativeTokens?.refreshToken,
        ).equals('refresh-1');
      });

      test('keeps its rotation when it lands after a switch away', () async {
        final client = live();
        await controller.setActiveConnection(_b);

        await client.onCredentialsChanged!(_nativeCredentials('refresh-1'));

        check(await storedRefreshToken()).equals('refresh-1');
      });

      test('is replaced when only the route changes', () async {
        final before = live();
        await controller.saveConnection(
          baseUrl: 'https://alpha.example',
          tailscaleRouting: ServerTailscaleRouting.always,
        );

        final after = live();
        check(identical(after, before)).isFalse();
        check(
          after.config.tailscaleRouting,
        ).equals(ServerTailscaleRouting.always);
      });

      test('keeps the route across token writes and turning Hermes off and '
          'on', () async {
        await controller.saveConnection(
          baseUrl: 'https://alpha.example',
          tailscaleRouting: ServerTailscaleRouting.never,
        );
        await controller.credentialsWriterFor(
          container.read(hermesConfigProvider),
        )(_nativeCredentials('refresh-1'));
        await controller.setEnabled(false);
        await controller.setEnabled(true);

        check(
          container.read(hermesConfigProvider).tailscaleRouting,
        ).equals(ServerTailscaleRouting.never);
      });
    });

    test(
      'a read during a rolled-back save never pairs the new address with '
      'the old secrets',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example'),
          _profile(_b, 'Beta', 'https://beta.example'),
        ], active: _a);
        final secrets = _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_api_key_v1:$_b': 'beta-key',
        });
        // The dashboard sign-out of the old address fails, so the save that
        // moved Beta to another server is undone.
        final cookies = _GatedCookieJar();
        final container = await _ready(secrets, cookies: cookies);
        addTearDown(container.dispose);
        final controller = container.read(hermesConfigProvider.notifier);

        final saving = controller.saveConnection(
          connectionId: _b,
          baseUrl: 'https://gamma.example',
          apiKeyChanged: true,
          apiKey: 'gamma-key',
        );
        await cookies.called.future;

        // An editor opens Beta while it points at the new server.
        final keyRead = Completer<void>();
        secrets.heldReads['hermes_api_key_v1:$_b'] = keyRead.future;
        final opening = controller.savedConnectionConfig(_b);
        await pumpEventQueue();

        // The rollback stops just before Beta's old address is written back.
        final restoring = Completer<void>();
        final restored = Completer<void>();
        PreferencesStore.debugOverride(
          PreferencesStore.instance,
          writeInterceptor: (_, key, value) async {
            if (key == PreferenceKeys.hermesConnections &&
                '$value'.contains('https://beta.example') &&
                !restoring.isCompleted) {
              restoring.complete();
              await restored.future;
            }
            return null;
          },
        );
        cookies.release.complete(false);
        await restoring.future;
        keyRead.complete();
        final opened = await opening;
        restored.complete();
        await check(saving).throws<StateError>();

        // Either consistent pair, or no address while the secrets change:
        // a key paired with the other address would go to the wrong server.
        check((opened.baseUrl, opened.apiKey)).has((pair) => switch (pair) {
          ('https://beta.example', 'beta-key') ||
          ('https://gamma.example', 'gamma-key') ||
          ('', _) => true,
          _ => false,
        }, 'consistent').isTrue();
        check(
          (await controller.savedConnectionConfig(_b)).baseUrl,
        ).equals('https://beta.example');
      },
    );

    test(
      'a read during a save never pairs the old address with new secrets',
      () async {
        _seedConnections([
          _profile(_a, 'Alpha', 'https://alpha.example'),
          _profile(_b, 'Beta', 'https://beta.example'),
        ], active: _a);
        final secrets = _Secrets({
          'hermes_api_key_v1:$_a': 'alpha-key',
          'hermes_api_key_v1:$_b': 'beta-key',
        });
        final container = await _ready(secrets);
        addTearDown(container.dispose);
        final controller = container.read(hermesConfigProvider.notifier);
        final keyRead = Completer<void>();
        secrets.heldReads['hermes_api_key_v1:$_b'] = keyRead.future;

        // An editor opens Beta while a save moves it to another server.
        final opening = controller.savedConnectionConfig(_b);
        await controller.saveConnection(
          connectionId: _b,
          baseUrl: 'https://gamma.example',
          apiKeyChanged: true,
          apiKey: 'gamma-key',
        );
        keyRead.complete();
        final opened = await opening;

        check(opened.baseUrl).equals('https://gamma.example');
        check(opened.apiKey).equals('gamma-key');
      },
    );

    test('a server URL too long to reload is refused', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
        _profile(_b, 'Beta', 'https://beta.example'),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);
      final document = PreferencesStore.getString(
        PreferenceKeys.hermesConnections,
      );
      final tooLong = 'https://beta.example/${'a' * 2100}';

      await check(
        controller.saveConnection(connectionId: _b, baseUrl: tooLong),
      ).throws<ArgumentError>();
      await check(
        controller.createConnection(baseUrl: tooLong, apiKey: 'key'),
      ).throws<ArgumentError>();

      check(
        PreferencesStore.getString(PreferenceKeys.hermesConnections),
      ).equals(document);
    });

    test('a rename of the active connection keeps its session', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      container.read(hermesActiveSessionProvider.notifier).set('alpha-session');

      await container
          .read(hermesConfigProvider.notifier)
          .saveConnection(baseUrl: 'https://alpha.example', name: 'Renamed');

      check(container.read(hermesConfigProvider).name).equals('Renamed');
      check(container.read(hermesActiveSessionProvider))
          .equals('alpha-session');
      check(
        container
            .read(hermesConfigProvider.notifier)
            .documentTrustPrincipalId(),
      ).equals(_principalFor(_a));
    });

    test('the first saved connection becomes active', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      final container = await _ready(_Secrets());
      addTearDown(container.dispose);

      await container
          .read(hermesConfigProvider.notifier)
          .saveConnection(
            baseUrl: 'https://first.example',
            apiKeyChanged: true,
            apiKey: 'first-key',
          );

      final config = container.read(hermesConfigProvider);
      check(config.connectionId).isNotNull();
      check(config.name).equals('first.example');
      check(config.apiKey).equals('first-key');
      check(HermesConnectionStore.readActiveId()).equals(config.connectionId);
    });

    test('two new connections saved back to back are both kept', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      final secrets = _Secrets();
      final container = await _ready(secrets);
      addTearDown(container.dispose);
      final gateway = container.read(hermesConnectionGatewayProvider);
      HermesConnectionDraft draft(String host) => HermesConnectionDraft(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://$host.example',
          apiKey: '$host-key',
        ),
        apiKeyChanged: true,
        sessionKeyChanged: true,
        desktopCredentialsChanged: true,
      );

      // Two editors save new connections before the first save has run, as
      // with slow storage.
      final [firstId, secondId] = await Future.wait([
        gateway.persist(draft('first')),
        gateway.persist(draft('second')),
      ]);

      check(
        container.read(hermesConnectionsProvider).map((profile) => profile.id),
      ).deepEquals([firstId, secondId]);
      final config = container.read(hermesConfigProvider);
      check(config.connectionId).equals(firstId);
      check(config.baseUrl).equals('https://first.example');
      check(config.apiKey).equals('first-key');
      check(await secrets.read(key: 'hermes_api_key_v1:$secondId'))
          .equals('second-key');
    });

    test('a saved draft keeps the route it chose', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      final gateway = container.read(hermesConnectionGatewayProvider);
      ServerTailscaleRouting routeOf(String id) => container
          .read(hermesConnectionsProvider)
          .singleWhere((profile) => profile.id == id)
          .tailscaleRouting;

      await gateway.persist(
        HermesConnectionDraft(
          config: container
              .read(hermesConfigProvider)
              .copyWith(tailscaleRouting: ServerTailscaleRouting.never),
          apiKeyChanged: false,
          sessionKeyChanged: false,
        ),
      );
      check(routeOf(_a)).equals(ServerTailscaleRouting.never);

      // A new connection beside the active one.
      final created = await gateway.persist(
        const HermesConnectionDraft(
          config: HermesConfig(
            baseUrl: 'https://beta.example',
            apiKey: 'beta-key',
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
          apiKeyChanged: true,
          sessionKeyChanged: true,
          desktopCredentialsChanged: true,
        ),
      );
      check(routeOf(created!)).equals(ServerTailscaleRouting.always);
    });

    test('an onboarding that fails puts the route back', () async {
      _seedConnections([
        _profile(
          _a,
          'Alpha',
          'https://alpha.example',
        ).copyWith(tailscaleRouting: ServerTailscaleRouting.never),
      ], active: _a);
      // The session key onboarding makes for the API server cannot be saved.
      final secrets = _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'})
        ..failWritePrefixes.add('hermes_session_key_v1');
      final container = await _ready(secrets);
      addTearDown(container.dispose);

      await check(
        container
            .read(hermesConnectionGatewayProvider)
            .commitOnboarding(
              HermesConnectionDraft(
                config: container
                    .read(hermesConfigProvider)
                    .copyWith(tailscaleRouting: ServerTailscaleRouting.always),
                apiKeyChanged: false,
                sessionKeyChanged: false,
              ),
              isCurrent: () => true,
            ),
      ).throws<HermesConnectionCommitException>();

      check(
        container.read(hermesConfigProvider).tailscaleRouting,
      ).equals(ServerTailscaleRouting.never);
      check(
        container.read(hermesConnectionsProvider).single.tailscaleRouting,
      ).equals(ServerTailscaleRouting.never);
    });

    test('a save without an active connection respects the limit', () async {
      // The active id names a profile that was never written, as after a
      // process kill while the first save of that connection committed.
      _seedConnections([
        for (var i = 0; i < kMaxHermesConnections; i++)
          _profile(
            '${'$i'.padLeft(8, '0')}-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            'Agent $i',
            'https://agent$i.example',
          ),
      ], active: _c);
      final container = await _ready(_Secrets());
      addTearDown(container.dispose);
      check(container.read(hermesConfigProvider).connectionId).isNull();
      final document = PreferencesStore.getString(
        PreferenceKeys.hermesConnections,
      );

      await check(
        container
            .read(hermesConfigProvider.notifier)
            .saveConnection(
              baseUrl: 'https://extra.example',
              apiKeyChanged: true,
              apiKey: 'extra-key',
            ),
      ).throws<StateError>();

      check(
        container.read(hermesConnectionsProvider),
      ).length.equals(kMaxHermesConnections);
      check(
        PreferencesStore.getString(PreferenceKeys.hermesConnections),
      ).equals(document);
      check(HermesConnectionStore.readActiveId()).equals(_c);
      check(container.read(hermesConfigProvider).connectionId).isNull();
    });
  });

  // A connection saved without a name is named after its host. Editing only
  // its URL kept that host as its name, still marked as derived.
  group('a name the URL gave', () {
    HermesConnectionProfile saved(ProviderContainer container, String id) =>
        container
            .read(hermesConnectionsProvider)
            .singleWhere((profile) => profile.id == id);

    test('follows an inactive connection to its new host', () async {
      _seedConnections([
        _profile(_a, 'Alpha', 'https://alpha.example'),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);
      final created = await controller.createConnection(
        baseUrl: 'https://beta.example',
        apiKey: 'beta-key',
      );
      check(saved(container, created).name).equals('beta.example');

      await controller.saveConnection(
        connectionId: created,
        baseUrl: 'https://gamma.example',
      );

      check(saved(container, created))
        ..has((it) => it.name, 'name').equals('gamma.example')
        ..has(
          (it) => it.nameSource,
          'nameSource',
        ).equals(HermesConnectionNameSource.derived);
    });

    test('follows the active connection to its new host', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      final container = await _ready(_Secrets());
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);
      await controller.saveConnection(
        baseUrl: 'https://first.example',
        apiKeyChanged: true,
        apiKey: 'first-key',
      );
      check(container.read(hermesConfigProvider).name).equals('first.example');

      await controller.saveConnection(baseUrl: 'https://second.example/v1');

      check(container.read(hermesConfigProvider).name).equals('second.example');
    });

    test('a name no URL gave stays when the URL is edited', () async {
      _seedConnections([
        // Typed, though it is a host.
        _profile(_a, 'alpha.example', 'https://alpha.example'),
        _profile(
          _b,
          'research-agent',
          'https://beta.example',
        ).copyWith(nameSource: HermesConnectionNameSource.server),
        // A connection carried over from before saved connections kept the
        // name it always had, marked as derived.
        _profile(
          _c,
          kHermesDefaultConnectionName,
          'https://gamma.example',
        ).copyWith(nameSource: HermesConnectionNameSource.derived),
      ], active: _a);
      final container = await _ready(
        _Secrets({'hermes_api_key_v1:$_a': 'alpha-key'}),
      );
      addTearDown(container.dispose);
      final controller = container.read(hermesConfigProvider.notifier);

      for (final id in [_a, _b, _c]) {
        await controller.saveConnection(
          connectionId: id,
          baseUrl: 'https://moved.example',
        );
      }

      check([
        for (final id in [_a, _b, _c]) saved(container, id).name,
      ]).deepEquals([
        'alpha.example',
        'research-agent',
        kHermesDefaultConnectionName,
      ]);
    });
  });

  test(
    'a name lookup after a test keeps the sign-in the test refreshed',
    () async {
      // Each refresh spends the refresh token it replaces.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final spent = <String>{};
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/status':
            request.response.write('{"auth_required":true}');
          case '/auth/native/refresh':
            final body = jsonDecode(await utf8.decodeStream(request)) as Map;
            final refreshToken = body['refresh_token'] as String;
            if (spent.add(refreshToken)) {
              request.response.write(
                jsonEncode({
                  'access_token': 'access-$refreshToken-next',
                  'refresh_token': '$refreshToken-next',
                  'expires_at':
                      DateTime.utc(2100).millisecondsSinceEpoch ~/ 1000,
                }),
              );
            } else {
              request.response.statusCode = HttpStatus.unauthorized;
            }
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      _seedConnections(
        [
          _profile(_a, 'Alpha', 'http://127.0.0.1:${server.port}').copyWith(
            mode: HermesBackendMode.desktopGateway,
            desktopAuthKind: HermesDesktopAuthKind.nativePkce,
          ),
        ],
        active: _a,
        enabled: false,
      );
      final secrets = _Secrets({
        'hermes_desktop_credentials_v1:$_a': jsonEncode(
          HermesDesktopCredentials(
            nativeTokens: HermesDesktopTokenSet(
              accessToken: 'access-refresh-0',
              refreshToken: 'refresh-0',
              expiresAt: DateTime.utc(2020),
            ),
          ).toJson(),
        ),
      });
      final container = await _ready(secrets);
      addTearDown(container.dispose);
      final gateway = container.read(hermesConnectionGatewayProvider);
      // With Hermes off there is no live client, so the test and the name
      // lookup each build one from the same draft and its expired tokens.
      final draft = container.read(hermesConfigProvider);

      await gateway.probe(draft);
      await gateway.suggestDisplayName(draft);

      check(
        container
            .read(hermesConfigProvider)
            .desktopCredentials
            ?.nativeTokens
            ?.refreshToken,
      ).equals('refresh-0-next');
      final stored = HermesDesktopCredentials.fromJson(
        jsonDecode(
          (await secrets.read(key: 'hermes_desktop_credentials_v1:$_a'))!,
        ),
      );
      check(stored.nativeTokens?.refreshToken).equals('refresh-0-next');
    },
  );

  // Over another route the live client cannot answer for the draft, so the
  // probe's client takes turns with the live one's renewal rather than
  // spend the refresh token it is spending.
  test('a test over a new route waits for the renewal in use', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sent = <String>[];
    final renewing = Completer<void>();
    final release = Completer<void>();
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/api/status':
          request.response.write('{"auth_required":true}');
        case '/auth/native/refresh':
          final body = jsonDecode(await utf8.decodeStream(request)) as Map;
          final refreshToken = body['refresh_token'] as String;
          if (sent.contains(refreshToken)) {
            sent.add(refreshToken);
            request.response.statusCode = HttpStatus.unauthorized;
            break;
          }
          sent.add(refreshToken);
          renewing.complete();
          await release.future;
          request.response.write(
            jsonEncode({
              'access_token': 'access-$refreshToken-next',
              'refresh_token': '$refreshToken-next',
              'expires_at': DateTime.utc(2100).millisecondsSinceEpoch ~/ 1000,
            }),
          );
        default:
          request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });
    _seedConnections([
      _profile(_a, 'Alpha', 'http://127.0.0.1:${server.port}').copyWith(
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.nativePkce,
      ),
    ], active: _a);
    final secrets = _Secrets({
      'hermes_desktop_credentials_v1:$_a': jsonEncode(
        HermesDesktopCredentials(
          nativeTokens: HermesDesktopTokenSet(
            accessToken: 'access-refresh-0',
            refreshToken: 'refresh-0',
            expiresAt: DateTime.utc(2020),
          ),
        ).toJson(),
      ),
    });
    final config = _TokenTurnsWatched();
    final container = await _ready(secrets, config: () => config);
    addTearDown(container.dispose);
    final live =
        container.read(hermesApiServiceProvider)! as HermesDesktopApiService;
    final liveHealth = live.health();
    await renewing.future;

    final probeAsked = config.watch = Completer<void>();
    final probing = container
        .read(hermesConnectionGatewayProvider)
        .probe(
          container
              .read(hermesConfigProvider)
              .copyWith(tailscaleRouting: ServerTailscaleRouting.never),
        );
    // The live renewal holds the token until the probe asks for it.
    await probeAsked.future;
    release.complete();
    await Future.wait([liveHealth, probing]);

    check(sent).deepEquals(['refresh-0']);
    final stored = HermesDesktopCredentials.fromJson(
      jsonDecode(
        (await secrets.read(key: 'hermes_desktop_credentials_v1:$_a'))!,
      ),
    );
    check(stored.nativeTokens?.refreshToken).equals('refresh-0-next');
  });

  test('maps a session identity back to its saved connection', () async {
    _seedConnections([
      _profile(_a, 'Alpha', 'https://alpha.example'),
      _profile(_b, 'Beta', 'https://beta.example/v1'),
    ], active: _a);
    final container = await _ready(_Secrets());
    addTearDown(container.dispose);
    final controller = container.read(hermesConfigProvider.notifier);

    check(
      controller
          .connectionForIdentity(_identityFor(_b, 'https://beta.example/v1'))
          ?.id,
    ).equals(_b);
    check(
      controller.connectionForIdentity(
        _identityFor(_c, 'https://beta.example/v1'),
      ),
    ).isNull();
  });
}

HermesDesktopCredentials _nativeCredentials(String refreshToken) =>
    HermesDesktopCredentials(
      nativeTokens: HermesDesktopTokenSet(
        accessToken: 'access-$refreshToken',
        refreshToken: refreshToken,
        expiresAt: DateTime.utc(2100),
      ),
    );

String _principalFor(String id) =>
    '${id.substring(0, 8)}-0000-4000-8000-000000000000';

HermesConnectionProfile _profile(
  String id,
  String name,
  String baseUrl, {
  DateTime? lastUsedAt,
}) => HermesConnectionProfile(
  id: id,
  name: name,
  nameSource: HermesConnectionNameSource.user,
  baseUrl: baseUrl,
  documentTrustPrincipalId: _principalFor(id),
  lastUsedAt: lastUsedAt,
);

void _seedConnections(
  List<HermesConnectionProfile> profiles, {
  required String active,
  bool enabled = true,
}) {
  PreferencesStore.debugOverride(
    InMemoryKeyValueStore(<String, Object?>{
      PreferenceKeys.hermesEnabled: enabled,
      PreferenceKeys.hermesConnections: HermesConnectionsDocument(
        connections: profiles,
      ).encode(),
      PreferenceKeys.hermesActiveConnectionId: active,
    }),
  );
}

String _identityFor(String id, String baseUrl) =>
    HermesLocalDocumentTrustStore.connectionIdentity(
      endpointIdentity: HermesConfig.connectionEndpoint(baseUrl)!,
      principalId: _principalFor(id),
    );

Future<void> _saveCopy(ProviderContainer container, String identity) =>
    container
        .read(hermesCopiedHistoryStoreProvider)
        .save(
          connectionIdentity: identity,
          sessionId: 'copy',
          messages: const [
            <String, dynamic>{'role': 'user', 'content': 'Tide tables'},
          ],
        );

Future<bool> _hasCopy(ProviderContainer container, String identity) async =>
    await container
        .read(hermesCopiedHistoryStoreProvider)
        .load(connectionIdentity: identity, sessionId: 'copy') !=
    null;

const _envelope = '<<<BEGIN_HERMES_UNTRUSTED_REFERENCE_1>>>notes';

Future<void> _rememberDocumentTrust(String connectionIdentity) =>
    HermesLocalDocumentTrustStore.remember(
      connectionIdentity: connectionIdentity,
      sessionId: 'session',
      messageId: 'message',
      promptText: 'Summarize\n\n$_envelope',
      documentEnvelopes: const [_envelope],
    );

final _storageAccount =
    HermesMixedSessionBindingTrustStore.durableStorageAccountIdentity(
      serverId: 'server',
      userId: 'user',
      tokenFingerprint: 'fingerprint',
    );

Future<void> _rememberSessionBinding(String connectionIdentity) =>
    HermesMixedSessionBindingTrustStore.remember(
      storageAccountIdentity: _storageAccount,
      conversationId: 'chat',
      assistantMessageId: 'assistant',
      sessionId: 'session',
      connectionIdentity: connectionIdentity,
    );

bool _sessionBindingTrusted(String connectionIdentity) =>
    HermesMixedSessionBindingTrustStore.trusts(
      storageAccountIdentity: _storageAccount,
      conversationId: 'chat',
      assistantMessageId: 'assistant',
      sessionId: 'session',
      connectionIdentity: connectionIdentity,
    );

/// The config controller, noting the first read of stored tokens or turn
/// at renewing asked for once [watch] is set.
final class _TokenTurnsWatched extends HermesConfigController {
  Completer<void>? watch;

  void _asked() {
    final watching = watch;
    if (watching != null && !watching.isCompleted) watching.complete();
  }

  @override
  ({
    HermesDesktopCredentialsWriter write,
    HermesDesktopTokensReader read,
    HermesDesktopTokenGuard guard,
  })
  tokenAccessFor(HermesConfig connection, {bool live = false}) {
    final access = super.tokenAccessFor(connection, live: live);
    return (
      write: access.write,
      read: () {
        _asked();
        return access.read();
      },
      guard: <T>(Future<T> Function() action) {
        _asked();
        return access.guard(action);
      },
    );
  }
}

Future<ProviderContainer> _ready(
  SecureKeyValueStore secrets, {
  CookieJarPort cookies = const NullCookieJarPort(),
  HermesDashboardSignOut? signOut,
  AppDatabase? database,
  HermesConfigController Function()? config,
}) async {
  final container = ProviderContainer(
    overrides: [
      if (config != null) hermesConfigProvider.overrideWith(config),
      secureStorageProvider.overrideWithValue(secrets),
      cookieJarProvider.overrideWithValue(cookies),
      if (signOut != null)
        hostHermesDashboardSignOutProvider.overrideWithValue(signOut),
      if (database != null)
        directLocalDatabaseProvider.overrideWithValue(database),
    ],
  );
  container.read(hermesConfigProvider);
  for (
    var i = 0;
    i < 100 && container.read(hermesSecretsLoadingProvider);
    i++
  ) {
    await Future<void>.delayed(Duration.zero);
  }
  check(container.read(hermesSecretsLoadingProvider)).isFalse();
  return container;
}

/// Secure storage that can fail, drop, or refuse reads by key prefix.
final class _Secrets extends InMemorySecureKeyValueStore {
  _Secrets([super.seed]);

  /// Each matching write throws once.
  final Set<String> failWritePrefixes = <String>{};

  /// Matching writes report success without storing anything.
  final Set<String> dropWritePrefixes = <String>{};

  final Set<String> failReadPrefixes = <String>{};

  /// The next read of each of these exact keys waits for its future.
  final Map<String, Future<void>> heldReads = <String, Future<void>>{};

  @override
  Future<String?> read({required String key}) async {
    if (failReadPrefixes.any(key.startsWith)) {
      throw StateError('secure storage unavailable');
    }
    await heldReads.remove(key);
    return super.read(key: key);
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    final failing = failWritePrefixes.where(key.startsWith).firstOrNull;
    if (failing != null) {
      failWritePrefixes.remove(failing);
      throw StateError('write failed');
    }
    if (dropWritePrefixes.any(key.startsWith)) return;
    await super.write(key: key, value: value);
  }
}

final class _RecordingCookieJar extends NullCookieJarPort {
  _RecordingCookieJar({this.clears = true});

  /// What [clearForOrigin] reports.
  final bool clears;
  final List<String> clearedOrigins = <String>[];

  @override
  Future<bool> clearForOrigin(String origin) async {
    clearedOrigins.add(origin);
    return clears;
  }
}

final class _GatedCookieJar extends NullCookieJarPort {
  final Completer<void> called = Completer<void>();

  /// What [clearForOrigin] reports, once it is completed.
  final Completer<bool> release = Completer<bool>();

  @override
  Future<bool> clearForOrigin(String origin) {
    if (!called.isCompleted) called.complete();
    return release.future;
  }
}

/// A WebView cookie store holding [held] for every origin, which logs its
/// clears into [log].
final class _HeldCookieJar extends NullCookieJarPort {
  _HeldCookieJar(this.log, {required this.held});

  final List<String> log;
  final Set<String> held;

  @override
  bool get isSupported => true;

  @override
  Future<Set<String>> identitiesFor(String origin) async => held;

  @override
  Future<bool> clearForOrigin(String origin) async {
    log.add('clear $origin');
    return true;
  }
}

/// A cookie identity, as the app's WebView cookie helper writes it.
String _cookie(String name) => '$name\u0000alpha.example\u0000/';
