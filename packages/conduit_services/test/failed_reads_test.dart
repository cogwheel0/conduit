@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_refused_reads.dart'
    show retryUnlessTailscaleRefused;
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show terminalAvailableServersProvider, terminalServiceProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show toolsListProvider;
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/providers/workspace_model_relationships.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tool_sign_in_watch.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An Open WebUI server whose [failing] path answers [status].
final class _Server implements HttpClientAdapter {
  String failing = '';
  int status = 503;
  final asked = <String>[];

  int reads(String path) => asked.where((p) => p.startsWith(path)).length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    asked.add(path);
    final fails = failing.isNotEmpty && path.startsWith(failing);
    return ResponseBody.fromString(
      switch (path) {
        _ when fails => '{}',
        '/api/v1/channels/' => '[{"id":"c1","name":"garden-club"}]',
        '/api/v1/tools/' => '[{"id":"ferry","name":"Ferry desk"}]',
        '/api/v1/users/user/settings' => '{"ui":{}}',
        '/api/v1/auths/' => '{"id":"me","name":"Robin"}',
        '/api/v1/folders/shed' =>
          '{"id":"shed","name":"Shed","data":{"terminal_id":"loom"}}',
        '/api/v1/terminals/' => '[{"id":"loom","name":"Loom room"}]',
        _ => '{}',
      },
      fails ? status : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _NothingKept implements OptimizedStorageService {
  @override
  Future<List<Tool>> getLocalTools() async => const [];

  @override
  Future<void> saveLocalTools(List<Tool> tools) async {}

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _NoKnowledge extends WorkspaceKnowledge {
  @override
  Future<WorkspaceCollectionState<WorkspaceKnowledgeSummary>> build() async =>
      const WorkspaceCollectionState();
}

final class _OneTool extends WorkspaceTools {
  @override
  Future<WorkspaceCollectionState<WorkspaceToolSummary>> build() async =>
      WorkspaceCollectionState(
        items: [
          WorkspaceToolSummary.fromJson(const {
            'id': 'ferry',
            'name': 'Ferry desk',
          }),
        ],
      );
}

final class _NoSkills extends WorkspaceSkills {
  @override
  Future<WorkspaceCollectionState<WorkspaceSkillSummary>> build() async =>
      const WorkspaceCollectionState();
}

final class _NoFolders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

final class _Listed extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'kestrel', name: 'Kestrel'),
  ];
}

final class _OneFolder extends Folders {
  @override
  Future<List<Folder>> build() async => const [
    Folder(id: 'shed', name: 'Shed'),
  ];
}

/// What the Mac waits for while its first read fails, by the retry rule the
/// app has there: told at once, and read again behind that.
void main() {
  late _Server server;

  ProviderContainer containerOf({
    Duration? Function(int, Object) retry = daemonProviderRetry,
    bool admin = false,
    List<Override> overrides = const [],
  }) {
    server = _Server();
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Home',
        url: 'https://openwebui.example.com',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    api.dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final container = ProviderContainer(
      retry: retry,
      overrides: [
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith(
          (ref) async => admin ? api.serverConfig : null,
        ),
        settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWith((ref) => 'token'),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        optimizedStorageServiceProvider.overrideWithValue(_NothingKept()),
        foldersProvider.overrideWith(admin ? _OneFolder.new : _NoFolders.new),
        currentUserProvider2.overrideWithValue(
          User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            role: admin ? 'admin' : 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) => <String, dynamic>{}),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  /// How [read] ended by now: its value, or its error.
  Object? Function() ended(Future<Object?> read) {
    Object? end;
    read.then((value) => end = value, onError: (Object error) => end = error);
    return () => end;
  }

  const moment = Duration(milliseconds: 50);

  test('the channels say so at once, and come by themselves', () {
    fakeAsync((time) {
      final container = containerOf();
      server.failing = '/api/v1/channels';
      var changes = 0;
      final channels = ChannelsService(
        container,
        events: EventBus()
          ..tap((event, _, _) {
            if (event == ConduitEventSpecs.channelsChanged.name) changes++;
          }),
      );
      for (var asked = 0; asked < 2; asked++) {
        final before = server.reads('/api/v1/channels');
        final end = ended(channels.list());
        time.elapse(moment);
        expect(end(), isA<Object>(), reason: 'asked $asked');
        expect(end(), isNot(isA<ChannelList>()), reason: 'asked $asked');
        expect(server.reads('/api/v1/channels'), before + 1);
      }
      server.failing = '';
      time.elapse(const Duration(seconds: 7));
      expect(changes, 1);
      final end = ended(channels.list());
      time.elapse(moment);
      expect((end()! as ChannelList).channels.single.name, 'garden-club');
    });
  });

  test('the profile says so at once, and is asked for by Try Again', () {
    fakeAsync((time) {
      final container = containerOf();
      server.failing = '/api/v1/auths/';
      final profile = ProfileService(container, auth: AuthService(container));
      for (var asked = 1; asked <= 2; asked++) {
        final end = ended(profile.get());
        time.elapse(moment);
        expect(end(), isA<DioException>());
        expect(server.reads('/api/v1/auths/'), asked);
      }
      server.failing = '';
      final end = ended(profile.get());
      time.elapse(moment);
      expect((end()! as ProfileDto).name, 'Robin');
    });
  });

  test('the account\'s settings and Memory say so at once, and are asked for by '
      'Try Again', () {
    fakeAsync((time) {
      final container = containerOf();
      final settings = CoreSettingsService(container);
      final memories = MemoriesService(container);
      server.failing = '/api/v1/users/user/settings';
      for (final read in [settings.getAccount, memories.list]) {
        for (var asked = 0; asked < 2; asked++) {
          final before = server.reads(server.failing);
          final end = ended(read());
          time.elapse(moment);
          expect(end(), isA<DioException>());
          expect(server.reads('/api/v1/users/user/settings'), before + 1);
        }
      }
      server.failing = '';
      final end = ended(settings.getAccount());
      time.elapse(moment);
      expect((end()! as AccountSettingsDto).available, isTrue);
    });
  });

  test("a model's choices fail together where one could not be read, and are "
      'empty where the account may not read them', () {
    fakeAsync((time) {
      Object? failure = StateError('no answer');
      var asked = 0;
      final container = containerOf(overrides: [
        workspaceBaseModelsProvider.overrideWith((ref) async => const []),
        workspaceKnowledgeProvider.overrideWith(_NoKnowledge.new),
        workspaceToolsProvider.overrideWith(_OneTool.new),
        workspaceSkillsProvider.overrideWith(_NoSkills.new),
        workspaceFunctionsProvider.overrideWith((ref) async {
          asked++;
          if (failure case final error?) throw error;
          return const [];
        }),
      ]);
      final workspace = WorkspaceService(container);
      for (var opened = 1; opened <= 2; opened++) {
        final end = ended(workspace.modelOptions());
        time.elapse(moment);
        expect(end(), same(failure));
        expect(asked, opened);
      }

      failure = const ApiError.authorization(statusCode: 403);
      final end = ended(workspace.modelOptions());
      time.elapse(moment);
      final options = end()! as WorkspaceModelOptions;
      expect(options.filters, isEmpty);
      expect(options.tools.single.id, 'ferry');
    });
  });

  test("a model's choices fail where the base models are refused, too", () {
    fakeAsync((time) {
      const refused = ApiError.authorization(statusCode: 403);
      final container = containerOf(overrides: [
        workspaceBaseModelsProvider.overrideWith((ref) async => throw refused),
        workspaceKnowledgeProvider.overrideWith(_NoKnowledge.new),
        workspaceToolsProvider.overrideWith(_OneTool.new),
        workspaceSkillsProvider.overrideWith(_NoSkills.new),
        workspaceFunctionsProvider.overrideWith((ref) async => const []),
      ]);
      final end = ended(WorkspaceService(container).modelOptions());
      time.elapse(moment);
      expect(end(), same(refused));
    });
  });

  test("a model is pinned after the account's settings couldn't be read: they "
      'are asked for again', () {
    for (final listed in [true, false]) {
      fakeAsync((time) {
        final container = containerOf(
          overrides: [modelsProvider.overrideWith(_Listed.new)],
        );
        final models = ModelsService(container);
        addTearDown(models.dispose);
        const settings = '/api/v1/users/user/settings';
        server.failing = settings;
        // While somebody shows them, they are tried again until that ends.
        container.listen(personalizationSettingsProvider, (_, _) {});
        final first = ended(models.list(const ModelListQuery()));
        time.elapse(const Duration(minutes: 2));
        expect((first()! as ModelList).canPin, isFalse);

        // Nobody tries any more.
        server.failing = '';
        final reads = server.reads(settings);
        time.elapse(const Duration(minutes: 2));
        expect(server.reads(settings), reads);

        if (listed) {
          final again = ended(models.list(const ModelListQuery()));
          time.elapse(const Duration(seconds: 1));
          expect((again()! as ModelList).canPin, isTrue);
        }
        final pinned = ended(
          models.setPinned(const SetModelPinned(id: 'kestrel', pinned: true)),
        );
        time.elapse(const Duration(seconds: 1));
        expect(pinned(), isA<ModelList>(), reason: 'listed: $listed');
        expect(server.reads('$settings/update'), 1);
      });
    }
  });

  test('a list of models waits for no settings that failed a moment ago', () {
    fakeAsync((time) {
      final container = containerOf(
        overrides: [modelsProvider.overrideWith(_Listed.new)],
      );
      final models = ModelsService(container);
      addTearDown(models.dispose);
      server.failing = '/api/v1/users/user/settings';
      ended(models.list(const ModelListQuery()));
      time.elapse(const Duration(seconds: 10));
      final again = ended(models.list(const ModelListQuery()));
      time.elapse(moment);
      expect(again(), isA<ModelList>());
    });
  });

  test('a list of the workspace says at once that it could not be read, and is '
      'asked for by Try Again', () {
    for (final kind in WorkspaceKind.values) {
      fakeAsync((time) {
        final container = containerOf(admin: true);
        final workspace = WorkspaceService(container);
        container.read(activeServerProvider);
        time.elapse(moment);
        server.failing = '/api/v1/';
        for (var tries = 1; tries <= 2; tries++) {
          final end = ended(workspace.list(WorkspaceQuery(kind: kind)));
          time.elapse(moment);
          expect(end(), isA<RpcError>(), reason: '$kind');
          expect(server.asked, hasLength(tries), reason: '$kind');
        }
        server.failing = '';
        final end = ended(workspace.list(WorkspaceQuery(kind: kind)));
        time.elapse(moment);
        expect(end(), isA<WorkspacePage>(), reason: '$kind');
      });
    }
  });

  test("an action on a knowledge base's files says at once that they couldn't "
      'be read', () {
    final actions = <String, Future<Object?> Function(WorkspaceService)>{
      'rename': (w) => w.fileAction(
        const WorkspaceFileAction(
          knowledgeId: 'reeds',
          fileId: 'f1',
          op: WorkspaceFileOp.rename,
          filename: 'tides.txt',
        ),
      ),
      'new folder': (w) => w.directoryAction(
        const WorkspaceDirectoryAction(
          knowledgeId: 'reeds',
          op: WorkspaceDirectoryOp.create,
          name: 'Maps',
        ),
      ),
      'clean up': (w) => w.knowledgeCleanup('reeds'),
      'attach': (w) => w.attachFiles(
        const WorkspaceFilesAttach(knowledgeId: 'reeds', fileIds: ['f1']),
      ),
    };
    for (final MapEntry(key: name, value: act) in actions.entries) {
      fakeAsync((time) {
        final container = containerOf(admin: true);
        final workspace = WorkspaceService(container);
        server.failing = '/api/v1/knowledge/';
        container.read(activeServerProvider);
        time.elapse(moment);
        final end = ended(act(workspace));
        time.elapse(moment);
        expect(end(), isA<Exception>(), reason: name);
      });
    }
  });

  test('the message box opens without the tools, and hears when they are '
      'there', () {
    fakeAsync((time) {
      final container = containerOf();
      server.failing = '/api/v1/tools';
      var heard = 0;
      watchToolSignIns(container, () => heard++);
      final composer = ComposerService(container);
      List<String>? offered() {
        final end = ended(composer.options());
        time.elapse(moment);
        final options = end();
        return options is ComposerOptions
            ? [for (final tool in options.tools) tool.name]
            : null;
      }

      expect(offered(), isEmpty);
      expect(heard, 0);
      server.failing = '';
      time.elapse(const Duration(seconds: 7));
      expect(heard, 1);
      expect(offered(), ['Ferry desk']);

      // As after a change of account, where the list before is still held.
      server.failing = '/api/v1/tools';
      container.invalidate(toolsListProvider);
      offered();
      expect(container.read(toolsListProvider).hasError, isTrue);
      server.failing = '';
      time.elapse(const Duration(seconds: 7));
      expect(container.read(toolsListProvider).hasError, isFalse);
      expect(heard, 2);
    });
  });

  test('tools that were refused are not asked for again on the phones, whose '
      'rule goes on', () {
    fakeAsync((time) {
      final container = containerOf(retry: retryUnlessTailscaleRefused);
      server
        ..failing = '/api/v1/tools'
        ..status = 403;
      container.read(toolsListProvider.future).ignore();
      time.elapse(const Duration(minutes: 1));
      expect(server.reads('/api/v1/tools'), 1);
    });
  });

  test('tools that were refused are not asked for again', () {
    fakeAsync((time) {
      final container = containerOf();
      server.failing = '/api/v1/tools';
      container.read(toolsListProvider.future).ignore();
      time.elapse(const Duration(seconds: 1));
      final tries = server.reads('/api/v1/tools');
      expect(tries, greaterThan(1));
      server.status = 403;
      time.elapse(const Duration(minutes: 1));
      expect(server.reads('/api/v1/tools'), tries + 1);
    });
  });

  test('the message box hears when the terminals have their names', () {
    fakeAsync((time) {
      final container = containerOf();
      server.failing = '/api/v1/users/user/settings';
      final events = EventBus();
      final models = ModelsService(container, events: events);
      addTearDown(models.dispose);
      var heard = 0;
      events.tap((event, _, _) {
        if (event == ConduitEventSpecs.modelsChanged.name) heard++;
      });
      final composer = ComposerService(container);
      String? machine() {
        final end = ended(
          composer.options(const ComposerOptionsQuery(folderId: 'shed')),
        );
        time.elapse(moment);
        return (end() as ComposerOptions?)?.folderTerminal?.name;
      }

      expect(machine(), 'loom');
      time.elapse(const Duration(seconds: 5));
      heard = 0;
      time.elapse(const Duration(seconds: 7));
      expect(heard, 0);
      server.failing = '';
      time.elapse(const Duration(seconds: 7));
      expect(heard, 1);
      expect(machine(), 'Loom room');

      // A saved chat's own read fails, with that list still there.
      server.failing = '/api/v1/users/user/settings';
      final read = container.read(terminalServiceProvider)!;
      read.getAvailableServers().ignore();
      time.elapse(const Duration(seconds: 1));
      expect(container.read(terminalAvailableServersProvider).hasValue, isTrue);
      server.failing = '';
      time.elapse(const Duration(seconds: 7));
      expect(heard, 2);
    });
  });

  test("the message box opens without the terminals' names", () {
    fakeAsync((time) {
      final container = containerOf();
      server.failing = '/api/v1/users/user/settings';
      final composer = ComposerService(container);
      for (var asked = 0; asked < 2; asked++) {
        final end = ended(
          composer.options(const ComposerOptionsQuery(folderId: 'shed')),
        );
        time.elapse(moment);
        expect(
          (end() as ComposerOptions?)?.folderTerminal?.id,
          'loom',
          reason: 'asked $asked',
        );
      }
    });
  });
}

final class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'home';
}
