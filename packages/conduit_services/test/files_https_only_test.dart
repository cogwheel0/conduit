@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart' show startTestCore, testDaemonPaths;

const _server = ServerConfig(
  id: 'home',
  name: 'Harbour',
  url: 'http://chat.example',
);

/// What each answer says of a file for a server that takes files at its https
/// address only. A note's recording is `note_recording_refused_test`'s, and
/// what `/upload` says of trying again `composer_test`'s.
void main() {
  late ApiService api;
  late List<Override> overrides;
  late ProviderContainer container;

  setUp(() async {
    api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    api.dio.httpClientAdapter = _HttpsOnly();
    addTearDown(api.dispose);
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    overrides = [
      apiServiceProvider.overrideWith((ref) => api),
      appDatabaseProvider.overrideWith((ref) => database),
      activeServerProvider.overrideWith((ref) async => _server),
      backendConfigProvider.overrideWith(_Config.new),
      currentUserProvider2.overrideWithValue(
        const User(
          id: 'user-1',
          username: 'ren',
          email: 'ren@example.com',
          role: 'user',
        ),
      ),
      authTokenProvider3.overrideWithValue('token'),
      authStateManagerProvider.overrideWith(_SignedIn.new),
      isAuthenticatedProvider2.overrideWithValue(true),
      modelsProvider.overrideWith(_Models.new),
      openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
      primaryAccountKindProvider.overrideWithValue(
        PrimaryAccountKind.openWebUi,
      ),
      selectedModelProvider.overrideWith(_NoModel.new),
      terminalServiceProvider.overrideWith((ref) => _Terminals(api)),
    ];
    container = ProviderContainer(overrides: overrides);
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
  });

  Future<void> refused(Future<Object?> ask, {bool httpsOnly = true}) =>
      check(ask).throws<RpcError>(
        (e) => e
            .has((e) => e.args['httpsOnly'], 'httpsOnly')
            .equals(httpsOnly ? 'true' : null),
      );

  test(
    "a file for the server's own terminal, not for one of its own",
    () async {
      final terminals = TerminalsService(container);
      addTearDown(terminals.dispose);
      for (final (id, httpsOnly) in [('box', true), ('bench', false)]) {
        final attached = await terminals.attach(TerminalAttach(serverId: id));
        await refused(
          terminals.upload(
            handle: attached.handle,
            directory: '/srv/',
            name: 'tides.txt',
            bytes: const [1],
          ),
          httpsOnly: httpsOnly,
        );
      }
    },
  );

  test('each route that takes a file for the server hands it on', () async {
    final folder = Directory.systemTemp.createTempSync('https-only');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder, overrides: overrides);
    addTearDown(runtime.dispose);
    final services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: runtime.window),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    addTearDown(runtime.beginShutdown);
    services.attach(runtime.container);
    final media = MediaService(ownServer: () async => null);
    addTearDown(media.close);
    final routes = ProtocolByteRoutes(services: () => services, media: media);
    final terminal = await services.terminals!.attach(
      const TerminalAttach(serverId: 'box'),
    );
    for (final (target, headers) in <(String, Map<String, String>)>[
      ('upload', {'x-conduit-filename': 'tides.txt'}),
      (
        'terminal-upload',
        {
          'x-conduit-filename': 'tides.txt',
          'x-conduit-terminal': terminal.handle,
          'x-conduit-directory': '/srv/',
        },
      ),
      // A dictation, and a recording in a note.
      ('transcribe?engine=server&model=heron', {'content-type': 'audio/wav'}),
      ('transcribe?engine=server&note=true', {'content-type': 'audio/wav'}),
    ]) {
      final answer = await routes.handle(
        ByteRequest(
          method: 'POST',
          url: Uri.parse(target),
          headers: headers,
          read: () => Stream.value(const [1, 2]),
        ),
      )!;
      check(because: target, answer.status).equals(502);
      check(
        because: target,
        (jsonDecode(answer.body! as String) as Map)['args'],
      ).isA<Map<String, dynamic>>()['httpsOnly'].equals('true');
    }
  });

  test("Knowledge's Add Text", () async {
    await refused(
      WorkspaceService(container).addText(
        const WorkspaceTextFile(
          knowledgeId: 'tides',
          filename: 'tides.txt',
          content: 'High water',
        ),
      ),
    );
  });

  test('a recording, and what is listed of it afterwards', () async {
    final voice = VoiceService(container, events: EventBus());
    final recordings = RecordingsService(
      drafts: DraftsService(container, temporary: TemporaryChats()),
      dictation: DictationService(container, voice: voice),
    );
    const draft = RecordingTarget();
    final id = (await recordings.begin(draft, sessionId: 'w')).id!;
    await recordings.append(
      RecordingChunk(id: id, pcm: base64Encode(Uint8List(3200))),
    );
    await recordings.close(RecordingRef(id: id));
    await refused(
      recordings.transcribe(RecordingTranscribe(id: id, modelId: 'heron')),
    );
    check((await recordings.list(draft)).recordings.single)
      ..has((r) => r.failure, 'failure').equals(RecordingFailure.transcription)
      ..has((r) => r.failureNeedsHttps, 'failureNeedsHttps').isTrue();
  });
}

/// Sends whatever comes to its http address on to its https one, which
/// answers reads.
final class _HttpsOnly implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await requestStream?.drain<void>();
    if (options.uri.isScheme('http')) {
      return ResponseBody.fromString(
        '',
        301,
        headers: {
          'location': ['${options.uri.replace(scheme: 'https')}'],
        },
      );
    }
    return ResponseBody.fromString(
      '{}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _SignedIn extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'token');
}

final class _Config extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async =>
      BackendConfig(serverId: _server.id, sttProvider: 'openai');
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'heron', name: 'Heron'),
  ];
}

final class _NoModel extends SelectedModel {
  @override
  Model? build() => null;
}

/// The server's own terminal ("box") and one connected directly, both of
/// which send a file on to https.
final class _Terminals extends TerminalService {
  _Terminals(super.api);

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => [
    TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'box',
      systemServerId: 'box',
      baseUrl: Uri.parse(_server.url),
    ),
    TerminalServerInfo(
      kind: TerminalServerKind.direct,
      selectionId: 'bench',
      baseUrl: Uri.parse('http://bench.example'),
    ),
  ];

  @override
  Future<TerminalServerFeatures> getFeatures(
    TerminalServerInfo server, {
    String? sessionScopeId,
  }) async => const TerminalServerFeatures(terminal: false);

  @override
  Future<void> uploadBytes(
    TerminalServerInfo server,
    String directory,
    List<int> bytes,
    String fileName, {
    required String sessionScopeId,
  }) => api.dio.post<void>(
    '${server.baseUrl}/files/upload',
    data: FormData.fromMap({'file': MultipartFile.fromBytes(bytes)}),
  );
}
