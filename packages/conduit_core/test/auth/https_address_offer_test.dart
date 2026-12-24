@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The https address offered for an http one, and what finding it sends.
void main() {
  final cases =
      (jsonDecode(
            File('test/fixtures/https_address_offer.json').readAsStringSync(),
          ) as Map<String, dynamic>)['cases']
          as List;

  late WorkerManager workers;
  late OptimizedStorageService storage;

  setUp(() async {
    final folder = await Directory.systemTemp.createTemp('https-offer');
    Hive.init(folder.path);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    workers = WorkerManager(maxConcurrentTasks: 1);
    storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: HiveBoxes(
        preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
        caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
        attachmentQueue: await Hive.openBox<dynamic>(
          HiveBoxNames.attachmentQueue,
        ),
        metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
      ),
      workerManager: workers,
    );
    addTearDown(() async {
      workers.dispose();
      await Hive.close();
      PreferencesStore.debugReset();
      await folder.delete(recursive: true);
    });
  });

  for (final example in cases.cast<Map<String, dynamic>>()) {
    test(
      '${example['name']}: ${example['offer'] ?? 'nothing offered'}',
      () async {
        final address = example['address'] as String;
        final account = example['account'] as String?;
        final savedToo = example['savedToo'] as String?;
        final config = ServerConfig(
          id: 'a',
          name: 'Chat',
          url: address,
          customHeaders: const {'X-Gate': 'synthetic', 'Cookie': 'proxy=1'},
        );
        await storage.saveServerConfigs([
          config,
          if (savedToo != null)
            ServerConfig(id: 'b', name: 'Other', url: savedToo),
        ]);
        await storage.setActiveServerId('a');
        await storage.bindAccountUser('a', 'user-a');
        await storage.saveAuthToken('live-a');
        final registry = await storage.getOpenWebUiRegistryStrict();
        final server = registry.server(registry.account('a')!.serverId)!;
        final endpoint = server.endpoints.single;
        final container = ProviderContainer(
          overrides: [
            optimizedStorageServiceProvider.overrideWithValue(storage),
            workerManagerProvider.overrideWithValue(workers),
            authTokenProvider3.overrideWithValue('live-a'),
            openWebUiRouteResolverProvider.overrideWith(
              () =>
                  _InUse(server.id, account == null ? 'another' : endpoint.id),
            ),
          ],
        );
        addTearDown(container.dispose);
        final network = await _Network.start(example);

        // Typed for a new server, and one saved. Only what is saved can be
        // in use, or saved twice.
        final saved = await HttpOverrides.runWithHttpOverrides(
          () => httpsAddressToOffer(
            container,
            config,
            serverId: server.id,
            endpointId: endpoint.id,
            savedAs: endpoint,
          ),
          network,
        );
        check(saved).equals(example['offer'] as String?);

        final Uri(:host, :port, :scheme) = Uri.parse(address);
        if (scheme != 'http' || port != 80) check(network.asked).isEmpty();
        for (final (:url, :gate, :cookie, :session) in network.asked) {
          check(because: '$url', url.host).equals(host);
          check(because: '$url', cookie).isFalse();
          if (url.isScheme('http')) check(because: '$url', gate).isFalse();
          if (account == null) check(because: '$url', session).isFalse();
        }

        if (account != null) {
          // The address in use, typed over with another host.
          network.asked.clear();
          final moved = await HttpOverrides.runWithHttpOverrides(
            () => httpsAddressToOffer(
              container,
              config.copyWith(url: 'http://moved.example'),
              serverId: server.id,
              endpointId: endpoint.id,
              savedAs: endpoint,
            ),
            network..location = 'https://moved.example/health',
          );
          check(moved).equals('https://moved.example');
          check(network.asked.where((request) => request.session)).isEmpty();
        }
        if (account == null && savedToo == null) {
          network.asked.clear();
          final typed = await HttpOverrides.runWithHttpOverrides(
            () => httpsAddressToOffer(container, config),
            network,
          );
          check(typed).equals(example['offer'] as String?);
          check(network.asked.where((request) => request.session)).isEmpty();
        }
      },
    );
  }
}

typedef _Asked = ({Uri url, bool gate, bool cookie, bool session});

/// Connects every request, whatever host it is for, to a stand-in for the
/// network of [_case].
final class _Network extends HttpOverrides {
  _Network._(this._server, this._case);

  static Future<_Network> start(Map<String, dynamic> example) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final network = _Network._(server, example);
    server.listen(network._answer);
    return network;
  }

  final HttpServer _server;
  final Map<String, dynamic> _case;
  late String? location = _case['location'] as String?;
  final _origins = <int, Uri>{};
  final asked = <_Asked>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async {
          if (url.isScheme('https') && _case['secure'] == 'badCertificate') {
            throw const HandshakeException('CERTIFICATE_VERIFY_FAILED');
          }
          final socket = await Socket.connect(_server.address, _server.port);
          _origins[socket.port] = Uri.parse(url.origin);
          return ConnectionTask.fromSocket(Future.value(socket), () {});
        };

  Future<void> _answer(HttpRequest request) async {
    final origin = _origins[request.connectionInfo!.remotePort]!;
    final headers = request.headers;
    final session = headers.value('authorization') != null;
    asked.add((
      url: origin.resolveUri(request.uri),
      gate: headers.value('X-Gate') != null,
      cookie: headers.value('cookie') != null,
      session: session,
    ));
    final response = request.response;
    if (location case final location? when origin.isScheme('http')) {
      response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(HttpHeaders.locationHeader, location);
    } else if (_case['secure'] == 'signInPage') {
      response
        ..headers.contentType = ContentType.html
        ..write('<html></html>');
    } else {
      final refused = session && _case['account'] == 'refused';
      response
        ..statusCode = refused ? HttpStatus.unauthorized : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'status': true,
            if (_case['secure'] == 'openWebUi') ...{
              'version': '0.14.2',
              'features': {'auth': true},
            },
            if (session) ...{
              'id': _case['account'] == 'same' ? 'user-a' : 'user-b',
              'email': 'ada@example.com',
              'name': 'Ada',
              'role': 'user',
            },
          }),
        );
    }
    await response.close();
  }
}

/// A resolver whose route is [endpointId] of [serverId], in use.
final class _InUse extends OpenWebUiRouteResolver {
  _InUse(this.serverId, this.endpointId);

  final String serverId;
  final String endpointId;

  @override
  OpenWebUiRouteStatus build() =>
      OpenWebUiRouteStatus(serverId: serverId, endpointId: endpointId);
}
