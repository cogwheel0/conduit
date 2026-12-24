@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// A form is for the connection as it was filled with it: once another window
/// saved anything the form can edit, it is refused, and nothing is merged.
void main() {
  late CoreRuntime runtime;
  late _HoldingStore store;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('filled-with-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    store = _HoldingStore();
    runtime = await startTestCore(temporary, secureStore: store);
    addTearDown(runtime.dispose);
  });

  Matcher refusedWith(String code) =>
      throwsA(isA<RpcError>().having((e) => e.code, 'code', code));
  final conflict = isA<RpcError>().having(
    (e) => e.code,
    'code',
    ConduitErrorCodes.conflict,
  );
  // What the Mac asks for before it says to reopen the connection.
  final changedElsewhere = throwsA(
    conflict.having((e) => e.args['reason'], 'reason', 'changedElsewhere'),
  );

  group('Direct', () {
    late DirectService direct;
    late DirectConnectionSummary filled;

    setUp(() async {
      direct = DirectService(runtime.container);
      filled = (await direct.save(
        const DirectConnectionEdit(
          name: 'Gateway',
          kind: DirectKind.openai,
          baseUrl: 'https://llm.example.com/v1',
          apiKey: 'old-key',
          customHeaders: <String, String>{'X-Lab': 'a'},
        ),
      )).connections.single;
    });

    /// What the Mac's form sends when nothing in it was touched.
    DirectConnectionEdit untouched(DirectConnectionSummary was) =>
        DirectConnectionEdit(
          id: was.id,
          name: was.name,
          kind: was.kind,
          baseUrl: was.baseUrl,
          apiMode: was.apiMode,
          apiVersion: was.apiVersion,
          apiKeyHeader: was.apiKeyHeader,
          modelIdPrefix: was.modelIdPrefix,
          enabled: was.enabled,
          manualModelIds: was.manualModelIds,
          allowSelfSignedCertificates: was.allowSelfSignedCertificates,
          tailscaleRouting: was.tailscaleRouting,
          tags: was.tags,
          filledWith: was,
        );
    Future<String?> storedKey() async =>
        (await runtime.container.read(directConnectionProfilesProvider.future))
            .single
            .apiKey;

    for (final (what, change)
        in <(String, DirectConnectionEdit Function(DirectConnectionEdit))>[
          ('name', (e) => e.copyWith(name: 'Theirs')),
          ('server', (e) => e.copyWith(baseUrl: 'https://other.example/v1')),
          ('path', (e) => e.copyWith(baseUrl: 'https://llm.example.com/v2')),
          ('slashes', (e) => e.copyWith(baseUrl: '${e.baseUrl}//')),
          ('API', (e) => e.copyWith(apiMode: DirectApiMode.responses)),
          ('API version', (e) => e.copyWith(apiVersion: '2024-10-21')),
          ('key header', (e) => e.copyWith(apiKeyHeader: true)),
          ('prefix', (e) => e.copyWith(modelIdPrefix: 'theirs')),
          ('switch', (e) => e.copyWith(enabled: false)),
          ('models', (e) => e.copyWith(manualModelIds: ['model-t'])),
          ('tags', (e) => e.copyWith(tags: ['theirs'])),
          ('route', (e) => e.copyWith(tailscaleRouting: 'always')),
          (
            'certificate setting',
            (e) => e.copyWith(allowSelfSignedCertificates: true),
          ),
          ('headers', (e) => e.copyWith(customHeaders: {'X-Theirs': 'c'})),
        ]) {
      test('is refused once its $what changed elsewhere', () async {
        final theirs = (await direct.save(change(untouched(filled))))
            .connections
            .single;
        final old = untouched(filled).copyWith(apiKey: 'typed');
        await expectLater(direct.save(old), changedElsewhere);
        await expectLater(direct.test(old), changedElsewhere);
        expect((await direct.list()).connections.single, theirs);
        expect(await storedKey(), isNot('typed'));
        // Filled anew, it saves.
        await direct.save(untouched(theirs).copyWith(apiKey: 'typed'));
        expect(await storedKey(), 'typed');
      });
    }

    test('a key changed or removed elsewhere stays so', () async {
      await direct.save(untouched(filled).copyWith(apiKey: 'their-key'));
      await direct.save(untouched(filled));
      expect(await storedKey(), 'their-key');
      await direct.save(untouched(filled).copyWith(apiKey: ''));
      await direct.save(untouched(filled).copyWith(name: 'Mine'));
      expect(await storedKey(), isNull);
    });

    test('is told so once its id is gone, if the window showed it', () async {
      final gone = untouched(filled).copyWith(id: 'gone');
      await expectLater(direct.save(gone), changedElsewhere);
      await expectLater(direct.test(gone), changedElsewhere);
      await expectLater(
        direct.save(gone.copyWith(filledWith: null)),
        refusedWith(ConduitErrorCodes.notFound),
      );
    });
  });

  // Kept in the Open WebUI account: the server's copy decides.
  for (final (what, failure, refusal) in <(String, Object, Matcher)>[
    (
      'the server\'s copy changed is refused as changed elsewhere',
      OpenWebUiDirectConnectionConflictException(_account),
      changedElsewhere,
    ),
    (
      'the account changed is refused, not blamed on another window',
      StateError('another account by now'),
      throwsA(conflict.having((e) => e.args, 'args', isEmpty)),
    ),
  ]) {
    test('a save to the account while $what', () async {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => null),
          openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
          openWebUiDirectConnectionsProvider.overrideWith(
            () => _RefusingAccount(failure),
          ),
        ],
      );
      addTearDown(container.dispose);
      await expectLater(
        DirectService(container).save(
          const DirectConnectionEdit(
            id: 'account-1',
            name: 'Mine',
            kind: DirectKind.openai,
            baseUrl: 'https://llm.example.com/v1',
          ),
        ),
        refusal,
      );
    });
  }

  group('Hermes', () {
    late HermesAdminService admin;
    late HermesConnectionDto filled;

    // The one in use is read from memory, any other from what is stored.
    Future<void> connect({required bool inUse}) async {
      final events = EventBus();
      admin = HermesAdminService(
        runtime.container,
        events: events,
        hermes: HermesService(runtime.container, events: events),
      );
      addTearDown(admin.dispose);
      Future<HermesConnectionDto> add(String name) async {
        final list = await admin.saveConnection(
          HermesConnectionEdit(
            name: name,
            baseUrl: 'http://127.0.0.1:9',
            apiKey: 'old-key',
            accessHeaders: const [
              HermesAccessHeaderEdit(name: 'X-Lab', value: 'a'),
            ],
          ),
        );
        return list.connections.firstWhere((c) => c.id == list.savedId);
      }

      final first = await add('First');
      filled = inUse ? first : await add('Second');
      expect(filled.active, inUse);
    }

    /// What the Mac's form sends when nothing in it was touched.
    HermesConnectionEdit untouched(HermesConnectionDto was) =>
        HermesConnectionEdit(
          id: was.id,
          baseUrl: was.baseUrl,
          mode: was.mode,
          desktopAuthKind: was.desktopAuthKind,
          desktopProfile: was.desktopProfile,
          allowSelfSignedCertificates: was.allowSelfSignedCertificates,
          tailscaleRouting: was.tailscaleRouting,
          filledWith: was,
        );
    HermesConfigController controller() =>
        runtime.container.read(hermesConfigProvider.notifier);
    Future<HermesConfig> stored() =>
        controller().savedConnectionConfig(filled.id);
    HermesConnectionDto shown(HermesConnections list) =>
        list.connections.firstWhere((c) => c.id == filled.id);

    for (final (what, change)
        in <(String, HermesConnectionEdit Function(HermesConnectionEdit))>[
          ('name', (e) => e.copyWith(name: 'Theirs')),
          ('server', (e) => e.copyWith(baseUrl: 'http://127.0.0.1:19')),
          ('path', (e) => e.copyWith(baseUrl: 'http://127.0.0.1:9/hermes')),
          ('kind', (e) => e.copyWith(mode: 'desktop')),
          ('sign-in', (e) => e.copyWith(desktopAuthKind: 'nativePkce')),
          ('profile', (e) => e.copyWith(desktopProfile: 'theirs')),
          ('route', (e) => e.copyWith(tailscaleRouting: 'always')),
          (
            'certificate setting',
            (e) => e.copyWith(allowSelfSignedCertificates: true),
          ),
          ('headers', (e) => e.copyWith(accessHeaders: const [])),
        ]) {
      for (final inUse in [true, false]) {
        test('${inUse ? 'in use' : 'not in use'}, is refused once its $what '
            'changed elsewhere', () async {
          await connect(inUse: inUse);
          final theirs = shown(
            await admin.saveConnection(
              change(untouched(filled)).copyWith(apiKey: 'their-key'),
            ),
          );
          final old = untouched(filled).copyWith(apiKey: 'typed');
          await expectLater(admin.saveConnection(old), changedElsewhere);
          await expectLater(admin.testConnection(old), changedElsewhere);
          await expectLater(admin.profiles(old), changedElsewhere);
          expect(shown(await admin.connections()), theirs);
          expect((await stored()).apiKey, 'their-key');
          // Filled anew, it saves.
          await admin.saveConnection(
            untouched(theirs).copyWith(apiKey: 'typed'),
          );
          expect((await stored()).apiKey, 'typed');
        });
      }
    }

    test('what a form only shows does not count, nor a key', () async {
      await connect(inUse: false);
      await admin.activate(filled.id);
      await controller().ensureSessionKey();
      await admin.saveConnection(
        untouched(filled).copyWith(apiKey: 'their-key'),
      );
      expect(shown(await admin.connections()), isNot(filled));
      await admin.saveConnection(untouched(filled).copyWith(name: 'Mine'));
      final now = await stored();
      expect(now.name, 'Mine');
      expect(now.apiKey, 'their-key');
      expect(now.sessionKey, isNotNull);
    });

    test('a save that fails for another reason does not blame a change '
        'elsewhere', () async {
      await connect(inUse: false);
      await controller().blockMutationsForAppDataClear();
      await expectLater(
        admin.saveConnection(untouched(filled)),
        throwsA(conflict.having((e) => e.args, 'args', isEmpty)),
      );
    });

    test('is told so once another window deleted it', () async {
      await connect(inUse: false);
      await admin.deleteConnection(filled.id);
      final old = untouched(filled).copyWith(apiKey: 'typed');
      for (final ask in [
        admin.saveConnection,
        admin.testConnection,
        admin.profiles,
      ]) {
        await expectLater(ask(old), changedElsewhere);
        await expectLater(
          ask(old.copyWith(filledWith: null)),
          refusedWith(ConduitErrorCodes.notFound),
        );
      }
    });

    test('of two saves at once the second is refused', () async {
      await connect(inUse: false);
      final first = admin.saveConnection(
        untouched(filled).copyWith(tailscaleRouting: 'always'),
      );
      await expectLater(
        admin.saveConnection(untouched(filled).copyWith(apiKey: 'typed')),
        changedElsewhere,
      );
      await first;
      expect((await stored()).apiKey, 'old-key');
    });

    test('the address a save blanks for moments is no change to what is '
        'asked meanwhile', () async {
      await connect(inUse: false);
      final writing = store.holdNextWrite();
      final saving = admin.saveConnection(
        untouched(filled).copyWith(apiKey: 'their-key'),
      );
      await writing;
      expect((await stored()).baseUrl, isEmpty);
      final asked = expectLater(admin.profiles(untouched(filled)), completes);
      await pumpEventQueue();
      store.release();
      await asked;
      await saving;
    });
  });
}

final _account = OpenWebUiDirectConnectionsSnapshot(
  serverId: 'server',
  accountId: 'account',
  records: [
    OpenWebUiDirectConnectionRecord(
      index: 0,
      profile: DirectConnectionProfile(
        id: 'account-1',
        name: 'Kept in the account',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://llm.example.com/v1',
      ),
      revision: 'r1',
      contentRevision: 'c1',
      rawConfig: const <String, dynamic>{},
      authType: 'bearer',
      compatibility: OpenWebUiDirectConnectionCompatibility.compatible,
    ),
  ],
  ui: const <String, dynamic>{},
  documentRevision: 'd1',
);

/// The account's connections, whose every save fails.
final class _RefusingAccount extends OpenWebUiDirectConnectionsController {
  _RefusingAccount(this.failure);

  final Object failure;

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() async => _account;

  @override
  Future<void> updateConnection(
    OpenWebUiDirectConnectionRecord record,
    DirectConnectionProfile profile, {
    String? authType,
  }) => Future.error(failure);
}

/// Secure storage whose next write can be held.
final class _HoldingStore extends InMemorySecureKeyValueStore {
  Completer<void>? _reached;
  final _released = Completer<void>();

  Future<void> holdNextWrite() => (_reached = Completer<void>()).future;
  void release() => _released.complete();

  @override
  Future<void> write({required String key, required String? value}) async {
    if (_reached case final reached?) {
      _reached = null;
      reached.complete();
      await _released.future;
    }
    await super.write(key: key, value: value);
  }
}
