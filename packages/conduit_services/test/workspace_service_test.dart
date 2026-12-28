@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server',
  name: 'Home server',
  url: 'https://home.invalid',
);

const _ava = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.com',
  name: 'Ava',
  role: 'user',
);

/// `workspace.*` over one signed-in account whose server answers from
/// memory.
void main() {
  late _Api api;
  late Object epoch;

  late _NoNetwork network;
  setUp(() {
    api = _Api();
    epoch = Object();
    // These tests answer from memory: any connection opened fails them.
    network = _NoNetwork();
    final previous = HttpOverrides.current;
    addTearDown(() => HttpOverrides.global = previous);
    HttpOverrides.global = network;
  });
  tearDown(() {
    api.dispose();
    expect(network.opened, 0, reason: 'a test reached the network');
  });

  BackendConfig config = BackendConfig(serverId: _server.id);
  ProviderContainer container({
    Duration? Function(int retryCount, Object error)? retry,
    ApiService? served,
  }) {
    final container = ProviderContainer(
      retry: retry,
      overrides: [
        apiServiceProvider.overrideWith((ref) => served ?? api),
        currentUserProvider2.overrideWith((ref) => _ava),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        // A config of this server whose version is not known: the clone is
        // tried, and a 404 or 405 may mean it has no clone.
        backendConfigProvider.overrideWith(() => _Config(config)),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('access that may have been saved is told as that', () async {
    final c = container(retry: (_, _) => null);
    await c.read(activeServerProvider.future);
    DioException unanswered(DioExceptionType type) => DioException(
      requestOptions: RequestOptions(path: '/x', method: 'POST'),
      type: type,
    );
    final asked = RequestOptions(path: '/x');
    for (final (failure, read, reason) in [
      (unanswered(DioExceptionType.receiveTimeout), null, 'notConfirmed'),
      (unanswered(DioExceptionType.connectionError), null, null),
      // A proxy's page for an answer.
      (const FormatException('<html>'), null, 'notConfirmed'),
      // Written, and what it kept can't be read.
      (null, null, 'notConfirmed'),
      (null, const FormatException('<html>'), 'notConfirmed'),
      (
        null,
        DioException.badResponse(
          statusCode: 403,
          requestOptions: asked,
          response: Response(requestOptions: asked, statusCode: 403),
        ),
        'notConfirmed',
      ),
      (
        null,
        DioException.badResponse(
          statusCode: 401,
          requestOptions: asked,
          response: Response(requestOptions: asked, statusCode: 401),
        ),
        null,
      ),
    ]) {
      final ended = read is DioException && read.response?.statusCode == 401;
      api
        ..accessError = failure
        ..skillReadError = read
        ..skillReads = [null];
      await expectLater(
        WorkspaceService(c).setAccess(
          const WorkspaceAccessEdit(kind: WorkspaceKind.skills, id: 's1'),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.args['reason'], 'reason', reason)
              .having(
                (e) => e.code == ConduitErrorCodes.sessionExpired,
                'the session ended',
                ended,
              ),
        ),
        reason: '$failure, $read',
      );
    }
  });

  for (final kind in WorkspaceKind.values) {
    test('a page in place of the answer to a save of who has access to '
        '${kind.name} leaves it open', () async {
      final asked = <String>[];
      final server = _Page((method) => asked.add(method));
      final real = ApiService(
        serverConfig: _server,
        workerManager: WorkerManager(),
        authToken: 'token',
      )..dio.httpClientAdapter = server;
      addTearDown(real.dispose);
      final c = container(retry: (_, _) => null, served: real);
      await c.read(activeServerProvider.future);

      await expectLater(
        WorkspaceService(c).setAccess(WorkspaceAccessEdit(kind: kind, id: 'x1')),
        throwsA(
          isA<RpcError>().having(
            (e) => e.args['reason'],
            'reason',
            'notConfirmed',
          ),
        ),
      );
      expect(asked, contains('POST'));
    });
  }

  test(
    'a duplicate read under one account is never made under the next',
    () async {
      final c = container();
      await c.read(activeServerProvider.future);
      final read = Completer<WorkspacePromptDetail?>();
      api.prompt = () => read.future;
      final copying = WorkspaceService(c).duplicate(
        const WorkspaceDuplicate(
          kind: WorkspaceKind.prompts,
          id: 'p1',
          suffix: '(copy)',
        ),
      );
      await api.asked.future;
      // Another account signs in while the prompt is read.
      epoch = Object();
      c.invalidate(openWebUiAuthSessionEpochProvider);
      read.complete(
        const WorkspacePromptSummary(
          id: 'p1',
          command: 'trail',
          name: 'Trail',
          content: 'Plan a private hike',
          userId: 'user-1',
        ),
      );
      await expectLater(
        copying,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect(
        api.created,
        isEmpty,
        reason: "Ava's prompt went to the next account",
      );
    },
  );

  test('an account that changes while a clone is out is never asked about '
      "the first account's skill", () async {
    final c = container();
    await c.read(activeServerProvider.future);
    api.skillReads = [_skill];
    final held = api.holdClone = Completer<void>();
    final copying = WorkspaceService(c).duplicate(
      const WorkspaceDuplicate(
        kind: WorkspaceKind.skills,
        id: 's1',
        suffix: '(copy)',
      ),
    );
    await api.cloneAsked.future;
    // Another account signs in while the clone is out; it answers 405.
    epoch = Object();
    c.invalidate(openWebUiAuthSessionEpochProvider);
    held.complete();
    await expectLater(
      copying,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(
      api.skillReadCount,
      1,
      reason: 'the next account was asked about the skill',
    );
    expect(api.createdSkills, isEmpty);
  });

  test('a copy made before another account signed in is never announced or '
      'read for the next one', () async {
    final c = container();
    await c.read(activeServerProvider.future);
    api.skillReads = [_skill];
    final copying = WorkspaceService(c).duplicate(
      const WorkspaceDuplicate(
        kind: WorkspaceKind.skills,
        id: 's1',
        suffix: '(copy)',
      ),
    );
    // The copy is made (the clone answered 404, the skill is still there);
    // another account signs in while the list is read again after it.
    final refreshed = api.holdList = Completer<void>();
    await api.listAsked.future;
    epoch = Object();
    c.invalidate(openWebUiAuthSessionEpochProvider);
    refreshed.complete();
    await expectLater(
      copying,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(api.createdSkills, hasLength(1));
    expect(
      api.skillReadCount,
      2,
      reason: "the copy was read for the next account",
    );
  });

  for (final (label, stale) in <(String, BackendConfig)>[
    (
      'an older version cached for this server',
      BackendConfig(serverId: _server.id, version: '0.11.0'),
    ),
    (
      'a version of another server',
      BackendConfig(serverId: 'elsewhere', version: '0.11.0'),
    ),
  ]) {
    test('$label never skips the server\'s own clone', () async {
      config = stale;
      final c = container();
      await c.read(activeServerProvider.future);
      // The cached config is in when the duplicate is asked.
      await c.read(backendConfigProvider.future);
      api.skillReads = [_skill];
      await WorkspaceService(c).duplicate(
        const WorkspaceDuplicate(
          kind: WorkspaceKind.skills,
          id: 's1',
          suffix: '(copy)',
        ),
      );
      expect(api.clones, ['s1'], reason: 'the server was not asked to clone');
    });
  }

  test('a skill gone when its clone answers 404 is not copied from the earlier read', () async {
    final c = container();
    await c.read(activeServerProvider.future);
    // Deleted on the server after the daemon read it: the clone and the
    // read after it both answer 404.
    api.skillReads = [_skill, null];
    await expectLater(
      WorkspaceService(c).duplicate(
        const WorkspaceDuplicate(
          kind: WorkspaceKind.skills,
          id: 's1',
          suffix: '(copy)',
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    expect(api.clones, ['s1']);
    expect(api.createdSkills, isEmpty, reason: 'a deleted skill was copied');
  });

  test('a skill still there when its clone answers 404 is copied, as a server '
      'without a clone needs', () async {
    final c = container();
    await c.read(activeServerProvider.future);
    api.skillReads = [_skill];
    final bus = EventBus();
    final changes = <WorkspaceChanged>[];
    bus.attach('window', (event) {
      if (event.event == ConduitEvents.workspaceChanged) {
        changes.add(WorkspaceChanged.fromJson(event.payload));
      }
    });
    await WorkspaceService(c, events: bus).duplicate(
      const WorkspaceDuplicate(
        kind: WorkspaceKind.skills,
        id: 's1',
        suffix: '(copy)',
      ),
    );
    expect(changes.single.kind, WorkspaceKind.skills);
    expect(api.createdSkills.map((f) => f.name), ['Trail notes (copy)']);
  });
}

const _skill = WorkspaceSkillSummary(
  id: 's1',
  name: 'Trail notes',
  content: 'Plan a private hike',
  userId: 'user-1',
);

/// A server that knows the model `x1`, behind a proxy that answers every save
/// with a page of its own.
final class _Page implements HttpClientAdapter {
  _Page(this.asked);

  final void Function(String method) asked;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked(options.method);
    final page = options.method == 'POST';
    return ResponseBody.fromString(
      page ? '<html>Sign in</html>' : '{"id": "x1", "name": "Heron"}',
      200,
      headers: {
        Headers.contentTypeHeader: [
          page ? 'text/html' : Headers.jsonContentType,
        ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The account's server, answered from memory.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  Future<WorkspacePromptDetail?> Function() prompt = () async => null;

  /// The prompt was asked for.
  final asked = Completer<void>();
  final created = <WorkspacePromptForm>[];

  /// What each skill read answers, in turn (the last one from then on):
  /// null is a 404.
  List<WorkspaceSkillDetail?> skillReads = [];
  Object? skillReadError;
  final clones = <String>[];
  final createdSkills = <WorkspaceSkillForm>[];

  static DioException _missing(String path) => _status(path, 404);

  static DioException _status(String path, int code) => DioException(
    requestOptions: RequestOptions(path: path),
    response: Response<void>(
      requestOptions: RequestOptions(path: path),
      statusCode: code,
    ),
  );

  /// The clone was asked for; [holdClone] keeps its answer back.
  final cloneAsked = Completer<void>();
  Completer<void>? holdClone;
  int skillReadCount = 0;

  @override
  Future<WorkspacePagedResponse<WorkspaceSkillSummary>> getWorkspaceSkills({
    String? query,
    String? viewOption,
    int page = 1,
  }) async {
    if (createdSkills.isNotEmpty && !listAsked.isCompleted) {
      listAsked.complete();
    }
    if (createdSkills.isNotEmpty) await holdList?.future;
    return const WorkspacePagedResponse(items: [], total: 0);
  }

  Object? accessError;

  @override
  Future<WorkspaceSkillDetail?> updateWorkspaceSkillAccess(
    String id,
    List<WorkspaceAccessGrantInput> grants,
  ) async {
    if (accessError case final error?) throw error;
    return _skill;
  }

  /// The list was read again after a copy was made; [holdList] keeps it.
  final listAsked = Completer<void>();
  Completer<void>? holdList;

  @override
  Future<WorkspaceSkillDetail?> getWorkspaceSkill(String id) async {
    if (skillReadError case final error?) throw error;
    skillReadCount++;
    // The last answer stays for every read after it.
    final answer = skillReads.length > 1
        ? skillReads.removeAt(0)
        : skillReads.single;
    if (answer == null) throw _missing('/api/v1/skills/id/$id');
    return answer;
  }

  @override
  Future<WorkspaceSkillDetail?> cloneWorkspaceSkill(
    String id, {
    required String newId,
    required String name,
  }) async {
    clones.add(id);
    if (!cloneAsked.isCompleted) cloneAsked.complete();
    if (holdClone case final hold?) await hold.future;
    throw _status('/api/v1/skills/id/$id/clone', holdClone == null ? 404 : 405);
  }

  @override
  Future<WorkspaceSkillDetail?> createWorkspaceSkill(
    WorkspaceSkillForm form,
  ) async {
    createdSkills.add(form);
    return WorkspaceSkillSummary(
      id: form.id,
      name: form.name,
      content: form.content,
      userId: 'user-1',
    );
  }

  @override
  Future<WorkspacePromptDetail?> getWorkspacePrompt(String id) {
    asked.complete();
    return prompt();
  }

  @override
  Future<WorkspacePromptDetail?> createWorkspacePrompt(
    WorkspacePromptForm form,
  ) async {
    created.add(form);
    return null;
  }
}

/// This server's config, as the test sets it.
final class _Config extends BackendConfigNotifier {
  _Config(this.config);
  final BackendConfig config;

  @override
  Future<BackendConfig?> build() async => config;
}

/// Counts every connection the code under test opens.
final class _NoNetwork extends HttpOverrides {
  int opened = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    opened++;
    return super.createHttpClient(context);
  }
}
