@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/openwebui_direct_connection_store.dart';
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
  // What a deletion waits for before its turn to write.
  late Future<void> removal;
  late Completer<void> removing;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('filled-with-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    store = _HoldingStore();
    removal = Future.value();
    removing = Completer<void>();
    runtime = await startTestCore(
      temporary,
      secureStore: store,
      overrides: [
        hostHermesConnectionRemovingProvider.overrideWithValue((_) {
          if (!removing.isCompleted) removing.complete();
          return removal;
        }),
      ],
    );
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

    test('the answer names what was saved, a new one too', () async {
      const other = DirectConnectionEdit(
        name: 'Other',
        kind: DirectKind.openai,
        baseUrl: 'https://other.example/v1',
      );
      final added = await direct.save(other);
      expect(
        added.connections.singleWhere((c) => c.id == added.savedId).name,
        'Other',
      );
      final edited = await direct.save(untouched(filled));
      expect(edited.savedId, filled.id);
      expect((await direct.list()).savedId, isNull);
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
  for (final (what, id, failure, refusal)
      in <(String, String?, Object, Matcher)>[
        (
          'the server\'s copy changed is refused as changed elsewhere',
          'account-1',
          OpenWebUiDirectConnectionConflictException(_account),
          changedElsewhere,
        ),
        (
          'the others changed is refused, with nothing to reopen',
          null,
          OpenWebUiDirectConnectionConflictException(_account),
          throwsA(
            conflict.having(
              (e) => e.args['reason'],
              'reason',
              'othersChangedElsewhere',
            ),
          ),
        ),
        (
          'the account changed is refused, not blamed on another window',
          'account-1',
          StateError('another account by now'),
          throwsA(conflict.having((e) => e.args, 'args', isEmpty)),
        ),
      ]) {
    test('a save to the account while $what', () async {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => null),
          openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
          openWebUiDirectConnectionStoreProvider.overrideWithValue(_inUse()),
          openWebUiDirectConnectionsProvider.overrideWith(
            () => _RefusingAccount(failure),
          ),
        ],
      );
      addTearDown(container.dispose);
      await expectLater(
        DirectService(container).save(
          DirectConnectionEdit(
            id: id,
            name: 'Mine',
            kind: DirectKind.openai,
            baseUrl: 'https://llm.example.com/v1',
            openWebUi: true,
          ),
        ),
        refusal,
      );
    });
  }

  test('connections held for another account than the one in use are neither '
      'listed nor tested', () async {
    final asked = <Uri>[];
    final provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => provider.close(force: true));
    provider.listen((request) {
      asked.add(request.uri);
      unawaited(request.response.close());
    });
    final url = 'http://127.0.0.1:${provider.port}/v1';
    for (final (user, theirs) in [('account', true), ('somebody', false)]) {
      final account = _SavingAccount(null, address: url);
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => null),
          openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
          openWebUiDirectConnectionStoreProvider.overrideWithValue(
            _inUse(user: user),
          ),
          openWebUiDirectConnectionsProvider.overrideWith(() => account),
          directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
        ],
      );
      addTearDown(container.dispose);
      final direct = DirectService(container);
      final held =
          (await container.read(openWebUiDirectConnectionsProvider.future))!;
      final listed = (await direct.list()).connections;
      expect(listed, hasLength(theirs ? 2 : 0));
      asked.clear();
      final tested = direct.test(
        DirectConnectionEdit(
          id: held.records.first.profile.id,
          name: 'first',
          kind: DirectKind.openai,
          baseUrl: url,
          openWebUi: true,
          allowPlainHttp: true,
        ),
      );
      if (theirs) {
        await tested;
        expect(asked, isNotEmpty);
      } else {
        await expectLater(tested, refusedWith(ConduitErrorCodes.notFound));
        expect(asked, isEmpty);
      }
    }
  });

  // What such a connection holds makes its id, and the list the answer is
  // read from may have changed on another device since the save.
  for (final (what, edits, meanwhile, known)
      in <(String, bool, void Function(_SavingAccount)?, bool)>[
        ('a new one', false, null, true),
        ('an edited one, under its new id', true, null, true),
        ('not one added after it', false, (a) => a.append('third'), true),
        ('not its neighbour', true, (a) => a.removeFirst(), true),
        ('none, if two are the same', false, (a) => a.append('other'), false),
      ]) {
    test('the answer names what was saved to the account: $what', () async {
      final account = _SavingAccount(meanwhile);
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => null),
          openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
          openWebUiDirectConnectionStoreProvider.overrideWithValue(_inUse()),
          openWebUiDirectConnectionsProvider.overrideWith(() => account),
          directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
        ],
      );
      addTearDown(container.dispose);
      final direct = DirectService(container);
      final second = (await direct.list()).connections[1];
      final list = await direct.save(
        DirectConnectionEdit(
          id: edits ? second.id : null,
          name: 'Mine',
          kind: DirectKind.openai,
          baseUrl: 'https://other.example/v1/',
          apiKey: 'key-other',
          openWebUi: true,
        ),
      );
      if (!known) return expect(list.savedId, isNull);
      expect(list.savedId, isNot(second.id));
      final saved = list.connections.singleWhere((c) => c.id == list.savedId);
      expect(saved.baseUrl, startsWith('https://other.example/v1'));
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

    test('is told so when it is deleted while its save waits', () async {
      await connect(inUse: false);
      final outcomes = <Object?>{};
      // Wherever between the save's look and its turn the deletion lands.
      for (var turns = 0; turns < 12; turns++) {
        final list = await admin.saveConnection(
          const HermesConnectionEdit(
            name: 'Going',
            baseUrl: 'http://127.0.0.1:9',
            apiKey: 'old-key',
          ),
        );
        final going = list.connections.firstWhere((c) => c.id == list.savedId);
        final removable = Completer<void>();
        removal = removable.future;
        removing = Completer<void>();
        final deleting = admin.deleteConnection(going.id);
        await removing.future;
        final saving = admin
            .saveConnection(untouched(going).copyWith(apiKey: 'typed'))
            .then<Object?>(
              (_) => 'saved',
              onError: (Object e) => e is RpcError ? e.args['reason'] : e,
            );
        for (var i = 0; i < turns; i++) {
          await null;
        }
        removable.complete();
        await deleting;
        outcomes.add(await saving);
      }
      expect(outcomes, contains('changedElsewhere'));
      expect(outcomes.difference({'saved', 'changedElsewhere'}), isEmpty);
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

OpenWebUiDirectConnectionRecord _record(
  int index,
  DirectConnectionProfile profile,
) => OpenWebUiDirectConnectionRecord(
  index: index,
  profile: profile,
  revision: 'r1',
  contentRevision: 'c1',
  rawConfig: const <String, dynamic>{},
  authType: 'bearer',
  compatibility: OpenWebUiDirectConnectionCompatibility.compatible,
);

OpenWebUiDirectConnectionsSnapshot _holding(
  List<OpenWebUiDirectConnectionRecord> records,
) => OpenWebUiDirectConnectionsSnapshot(
  serverId: 'server',
  accountId: 'account',
  records: records,
  ui: const <String, dynamic>{},
  documentRevision: 'd1',
);

final _account = _holding([
  _record(
    0,
    DirectConnectionProfile(
      id: 'account-1',
      name: 'Kept in the account',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://llm.example.com/v1',
    ),
  ),
]);

/// The account's connections, whose every save fails.
final class _RefusingAccount extends OpenWebUiDirectConnectionsController {
  _RefusingAccount(this.failure);

  final Object failure;

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() async => _account;

  @override
  Future<void> add(DirectConnectionProfile profile, {String? authType}) =>
      Future.error(failure);

  @override
  Future<void> updateConnection(
    OpenWebUiDirectConnectionRecord record,
    DirectConnectionProfile profile, {
    String? authType,
  }) => Future.error(failure);
}

/// An account's connections as Open WebUI keeps them, two at first. After a
/// save, another device's change comes in before they are read again.
final class _SavingAccount extends OpenWebUiDirectConnectionsController {
  _SavingAccount(this.meanwhile, {this.address});

  /// Where both are, one for each otherwise.
  final String? address;

  final void Function(_SavingAccount)? meanwhile;
  final _codec = OpenWebUiDirectConnectionsCodec(
    serverId: 'server',
    accountId: 'account',
  );
  Map<String, dynamic> _ui = const {};

  void append(String host) => _ui = _codec.addProfileToUi(
    _ui,
    DirectConnectionProfile(
      id: host,
      name: host,
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: address ?? 'https://$host.example/v1',
      apiKey: 'key-$host',
    ),
  );

  void removeFirst() => _ui = _codec.deleteProfileFromUi(_ui, index: 0);

  OpenWebUiDirectConnectionsSnapshot _read() => _codec.decode({'ui': _ui});

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() async {
    append('first');
    append('second');
    return _read();
  }

  void _write(Map<String, dynamic> ui) {
    _ui = ui;
    meanwhile?.call(this);
    state = AsyncData(_read());
  }

  @override
  Future<void> add(DirectConnectionProfile profile, {String? authType}) async =>
      _write(_codec.addProfileToUi(_ui, profile, authType: authType));

  @override
  Future<void> updateConnection(
    OpenWebUiDirectConnectionRecord record,
    DirectConnectionProfile profile, {
    String? authType,
  }) async => _write(
    _codec.updateProfileInUi(
      _ui,
      index: record.index,
      profile: profile,
      rawConfig: record.rawConfig,
      authType: authType ?? record.authType,
    ),
  );
}

/// The account in use, whose connections these are.
OpenWebUiDirectConnectionStore _inUse({String user = 'account'}) =>
    OpenWebUiDirectConnectionStore(
      serverId: 'server',
      accountId: user,
      readSettings: () async => const {},
      writeSettings: (_, _) => throw UnimplementedError(),
    );

final class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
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
