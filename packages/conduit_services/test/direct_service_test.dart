@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show
        DirectConnectionProfilesController,
        directConnectionProfilesProvider,
        directModelRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart'
    show Models, modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// `direct.*` over the real core: profiles land in the daemon's
/// secure store, and nothing secret ever comes back out.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late DirectService direct;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('direct-service-test');
    runtime = await startTestCore(temporary);
    direct = DirectService(runtime.container);
  });

  tearDownAll(() async {
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  const edit = DirectConnectionEdit(
    name: 'Work gateway',
    kind: DirectKind.openai,
    baseUrl: 'https://llm.example.com/v1',
    apiKey: 'sk-secret-value',
    customHeaders: <String, String>{'X-Team': 'platform'},
  );

  test('starts empty', () async {
    expect((await direct.list()).connections, isEmpty);
  });

  test('a saved key is reported, never returned', () async {
    final list = await direct.save(edit);
    final saved = list.connections.single;
    expect(saved.hasApiKey, isTrue);
    expect(saved.customHeaderNames, <String>['X-Team']);
    final wire = jsonEncode(list.toJson());
    expect(wire, isNot(contains('sk-secret-value')));
    expect(wire, isNot(contains('platform')));
  });

  test('null keeps the key; empty clears it', () async {
    final id = (await direct.list()).connections.single.id;
    final kept = await direct.save(
      DirectConnectionEdit(
        id: id,
        name: 'Renamed',
        kind: DirectKind.openai,
        baseUrl: 'https://llm.example.com/v1',
      ),
    );
    expect(kept.connections.single.name, 'Renamed');
    expect(kept.connections.single.hasApiKey, isTrue);

    final cleared = await direct.save(
      DirectConnectionEdit(
        id: id,
        name: 'Renamed',
        kind: DirectKind.openai,
        baseUrl: 'https://llm.example.com/v1',
        apiKey: '',
      ),
    );
    expect(cleared.connections.single.hasApiKey, isFalse);
  });

  test('a key does not follow the URL to a new origin', () async {
    final id = (await direct.list()).connections.single.id;
    await direct.save(edit.copyWith(id: id));
    final moved = await direct.save(
      DirectConnectionEdit(
        id: id,
        name: 'Work gateway',
        kind: DirectKind.openai,
        baseUrl: 'https://elsewhere.example.net/v1',
      ),
    );
    expect(moved.connections.single.hasApiKey, isFalse);
    expect(moved.connections.single.customHeaderNames, isEmpty);
  });

  test('a typed international address is saved in its network form, and '
      'keeps its key when typed again', () async {
    final id = (await direct.list()).connections.single.id;
    for (final apiKey in ['sk-secret-value', null]) {
      final saved = await direct.save(
        DirectConnectionEdit(
          id: id,
          name: 'Work gateway',
          kind: DirectKind.openai,
          baseUrl: 'https://b\u00fccher.example/v1',
          apiKey: apiKey,
        ),
      );
      expect(
        saved.connections.single.baseUrl,
        'https://xn--bcher-kva.example/v1',
      );
      expect(saved.connections.single.hasApiKey, isTrue);
    }
    expect(
      DirectService.apply(
        edit.copyWith(baseUrl: 'https://b\u00fccher.example/v1'),
        null,
      ).baseUrl,
      'https://xn--bcher-kva.example/v1',
    );
    // One saved as it was typed before stays, whatever else is edited.
    const before = 'https://b\u00fccher.example/v1';
    final profiles = runtime.container.read(
      directConnectionProfilesProvider.notifier,
    );
    final stored = (await runtime.container.read(
      directConnectionProfilesProvider.future,
    )).single;
    await profiles.upsert(stored.copyWith(baseUrl: before));
    final renamed = await direct.save(
      DirectConnectionEdit(
        id: id,
        name: 'Renamed',
        kind: DirectKind.openai,
        baseUrl: before,
      ),
    );
    expect(renamed.connections.single.name, 'Renamed');
    expect(renamed.connections.single.baseUrl, before);
  });

  test('an invalid address is refused, not stored', () async {
    await expectLater(
      direct.save(
        const DirectConnectionEdit(
          name: 'Broken',
          kind: DirectKind.ollama,
          baseUrl: 'ftp://nope',
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    expect((await direct.list()).connections, hasLength(1));
  });

  test('testing an unreachable server says so', () async {
    final result = await direct.test(
      const DirectConnectionEdit(
        name: 'Nothing here',
        kind: DirectKind.ollama,
        // A port nothing listens on.
        baseUrl: 'http://127.0.0.1:9',
      ),
    );
    expect(result.reachable, isFalse);
  });

  test('tags, and a client certificate known only by its file name', () async {
    final current = (await direct.list()).connections.single;
    final id = current.id;
    // At the address it has now: moving it leaves saved TLS material behind.
    final here = edit.copyWith(baseUrl: current.baseUrl);
    const pem =
        '-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----\n';
    final list = await direct.save(
      here.copyWith(
        id: id,
        apiKey: null,
        customHeaders: null,
        tags: const <String>[' work ', ''],
        certificatePem: pem,
        certificateLabel: 'client.pem',
      ),
    );
    final saved = list.connections.single;
    expect(saved.tags, <String>['work']);
    expect(saved.certificateLabel, 'client.pem');
    expect(jsonEncode(list.toJson()), isNot(contains('MIIBfake')));

    // Left out, it stays; sent empty, it goes -- with its name.
    final kept = await direct.save(here.copyWith(id: id, apiKey: null));
    expect(kept.connections.single.certificateLabel, 'client.pem');
    final cleared = await direct.save(
      here.copyWith(id: id, apiKey: null, certificatePem: ''),
    );
    expect(cleared.connections.single.certificateLabel, isNull);

    // Picked together with another server's address, it is saved for it.
    final moved = await direct.save(
      here.copyWith(
        id: id,
        baseUrl: 'https://elsewhere.example.net/v1',
        apiKey: null,
        customHeaders: null,
        certificatePem: pem,
        certificateLabel: 'moved.pem',
      ),
    );
    expect(moved.connections.single.certificateLabel, 'moved.pem');
    expect(moved.connections.single.hasApiKey, isFalse);
  });

  test('disable, remove, and where history is kept', () async {
    final id = (await direct.list()).connections.single.id;
    expect(
      (await direct.setEnabled(id, false)).connections.single.enabled,
      isFalse,
    );
    expect((await direct.setHistory(localOnly: true)).localHistory, isTrue);
    expect((await direct.setHistory(localOnly: false)).localHistory, isFalse);
    expect((await direct.remove(id)).connections, isEmpty);
  });

  group('a URL moved to another origin', () {
    const stored = DirectConnectionEdit(
      name: 'Probe me',
      kind: DirectKind.openai,
      baseUrl: 'https://llm.example.com/v1',
      apiKey: 'sk-probe-secret',
      customHeaders: <String, String>{'X-Probe': 'team-secret'},
    );

    test('takes no stored secret along, in the shared edit', () {
      final previous = DirectService.apply(stored, null);
      final moved = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://elsewhere.example.net/v1',
          apiKey: null,
          customHeaders: null,
        ),
        previous,
      );
      expect(moved.apiKey, isNull);
      expect(moved.customHeaders, isEmpty);

      // The same origin keeps them; one typed again goes with the URL.
      final samePlace = DirectService.apply(
        stored.copyWith(name: 'Renamed', apiKey: null, customHeaders: null),
        previous,
      );
      expect(samePlace.apiKey, 'sk-probe-secret');
      final retyped = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://elsewhere.example.net/v1',
          apiKey: 'sk-typed-again',
          customHeaders: null,
        ),
        previous,
      );
      expect(retyped.apiKey, 'sk-typed-again');
      expect(retyped.customHeaders, isEmpty, reason: 'saved headers moved');
      // A header typed again takes only itself, not the saved key.
      final headerRetyped = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://elsewhere.example.net/v1',
          apiKey: null,
          customHeaders: const <String, String>{'X-New': 'typed'},
        ),
        previous,
      );
      expect(headerRetyped.apiKey, isNull, reason: 'the saved key moved');
      expect(headerRetyped.customHeaders, <String, String>{'X-New': 'typed'});
      // No Authentication (the key cleared) types no header again either.
      final keyCleared = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://elsewhere.example.net/v1',
          apiKey: '',
          customHeaders: null,
        ),
        previous,
      );
      expect(keyCleared.customHeaders, isEmpty, reason: 'saved headers moved');

      // A client certificate typed for the new place is not the key or the
      // headers typed again: they stay behind.
      final certificateOnly = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://elsewhere.example.net/v1',
          apiKey: null,
          customHeaders: null,
          certificatePem: '-----BEGIN CERTIFICATE-----\nnew\n',
          privateKeyPem: '-----BEGIN PRIVATE KEY-----\nnew\n',
        ),
        previous,
      );
      expect(certificateOnly.apiKey, isNull);
      expect(certificateOnly.customHeaders, isEmpty);
      // It goes along itself, and a file picked alone takes no saved one.
      expect(certificateOnly.hasMutualTlsCredentials, isTrue);
      final certificateAlone = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://third.example.net/v1',
          certificatePem: '-----BEGIN CERTIFICATE-----\nnewer\n',
          certificateLabel: 'newer.pem',
        ),
        certificateOnly,
      );
      expect(certificateAlone.mtlsCertificateLabel, 'newer.pem');
      expect(certificateAlone.mtlsPrivateKeyPem, isNull);

      // Nor is an empty set of headers: it types nothing.
      final noHeaders = DirectService.apply(
        stored.copyWith(
          baseUrl: 'https://elsewhere.example.net/v1',
          apiKey: null,
          customHeaders: const <String, String>{},
        ),
        previous,
      );
      expect(noHeaders.apiKey, isNull);
    });

    // The window lists saved headers by name only: a header added to them
    // joins them, and an empty value takes one away.
    test('a header added keeps the saved ones', () {
      final previous = DirectService.apply(stored, null);
      final added = DirectService.apply(
        stored.copyWith(
          apiKey: null,
          customHeaders: const <String, String>{'X-Other': 'more'},
        ),
        previous,
      );
      expect(added.customHeaders, <String, String>{
        'X-Probe': 'team-secret',
        'X-Other': 'more',
      });
      final removed = DirectService.apply(
        stored.copyWith(
          apiKey: null,
          customHeaders: const <String, String>{'x-probe': ''},
        ),
        added,
      );
      expect(removed.customHeaders, <String, String>{'X-Other': 'more'});
    });

    // Open WebUI keeps a key only under bearer: a key typed for a
    // connection without one turns bearer on, and clearing it turns it off.
    test('an account connection takes the sign-in the edit chose', () {
      String auth(String? key, String saved) =>
          DirectService.openWebUiAuthType(stored.copyWith(apiKey: key), saved);
      expect(auth('sk-typed', 'none'), 'bearer');
      expect(auth('', 'bearer'), 'none');
      expect(auth(null, 'bearer'), 'bearer');
      expect(auth(null, 'none'), 'none');
    });

    test('a test probe sends the new server no stored secret', () async {
      final heard = <Map<String, String?>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        heard.add(<String, String?>{
          'authorization': request.headers.value('authorization'),
          'x-probe': request.headers.value('x-probe'),
        });
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(<String, Object>{'data': <Object>[]}),
        );
        await request.response.close();
      });
      final id = (await direct.save(stored)).connections
          .firstWhere((connection) => connection.name == 'Probe me')
          .id;
      addTearDown(() => direct.remove(id));
      final elsewhere = 'http://127.0.0.1:${server.port}/v1';

      await direct.test(
        stored.copyWith(
          id: id,
          baseUrl: elsewhere,
          apiKey: null,
          customHeaders: null,
        ),
      );
      expect(heard, isNotEmpty);
      for (final request in heard) {
        expect(request['authorization'] ?? '', isNot(contains('sk-probe')));
        expect(request['x-probe'], isNull);
      }

      heard.clear();
      await direct.test(
        stored.copyWith(
          id: id,
          baseUrl: elsewhere,
          apiKey: 'sk-typed-again',
          customHeaders: null,
        ),
      );
      expect(
        heard.map((request) => request['authorization']),
        contains('Bearer sk-typed-again'),
      );
    });
  });

  test('models.list waits for reloading direct profiles so Ollama references are not dropped', () async {
    final profile = DirectConnectionProfile(
      id: 'ollama-bench',
      name: 'Bench Ollama',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'http://127.0.0.1:11434',
      enabled: true,
      manualModelIds: const <String>['llama3.2'],
    );
    final registry = DirectModelRegistry();
    final minted = registry.replaceProfileModels(profile, [
      DirectRemoteModel(id: 'llama3.2', name: 'Llama 3.2'),
    ]);
    final reload = Completer<List<DirectConnectionProfile>>();
    final profileLoadStarted = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        ...signedOut,
        directModelRegistryProvider.overrideWithValue(registry),
        directConnectionProfilesProvider.overrideWith(
          () => _ReloadingDirectProfiles(reload.future, profileLoadStarted),
        ),
        modelsProvider.overrideWith(() => _FixedModels(minted)),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);

    final listing = ModelsService(container).list();
    await profileLoadStarted.future;
    reload.complete(<DirectConnectionProfile>[profile]);

    final list = await listing;
    expect(
      list.models.single.ollama,
      const OllamaModelRef(
        profileId: 'ollama-bench',
        remoteModelId: 'llama3.2',
      ),
    );
  });
}

final class _ReloadingDirectProfiles
    extends DirectConnectionProfilesController {
  _ReloadingDirectProfiles(this._future, this._started);

  final Future<List<DirectConnectionProfile>> _future;
  final Completer<void> _started;

  @override
  Future<List<DirectConnectionProfile>> build() {
    if (!_started.isCompleted) {
      _started.complete();
    }
    return _future;
  }
}

final class _FixedModels extends Models {
  _FixedModels(this._models);

  final List<core.Model> _models;

  @override
  Future<List<core.Model>> build() async => _models;
}
