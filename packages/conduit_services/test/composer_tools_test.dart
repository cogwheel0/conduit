@TestOn('vm')
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show
        AuthNavigationState,
        authNavigationStateProvider,
        authTokenProvider3,
        currentUserProvider2,
        isAuthenticatedProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show pendingOpenWebUiChatSettingsProvider, webSearchEnabledProvider;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        hermesCapabilitiesProvider,
        hermesConfigProvider,
        hermesSecretsLoadingProvider;
import 'package:conduit_core/features/terminal/models/terminal_models.dart'
    show TerminalServerInfo, TerminalServerKind;
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show terminalAvailableServersProvider;
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show ToolsList, selectedTerminalIdProvider, toolsListProvider;
import 'package:conduit_core/features/tools/tool_sign_in.dart'
    show ToolSignInException, ToolSignInFailure;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tool_sign_in_watch.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';


/// What the composer offers of the tools and features: which count for the
/// model, their sign-ins, and what is kept of them on this computer.
void main() {
  test('windows hear that a tool sign-in began to count or ended, and no list '
      'is read for it', () async {
    var reads = 0;
    final container = ProviderContainer(
      overrides: [toolsListProvider.overrideWith(() => _Tools(() => reads++))],
    );
    addTearDown(container.dispose);
    var heard = 0;
    final watch = watchToolSignIns(container, () => heard++);
    addTearDown(watch.close);
    await pumpEventQueue();
    expect(reads, 0);

    await container.read(toolsListProvider.future);
    await pumpEventQueue();
    expect(heard, 0);
    final tools = container.read(toolsListProvider.notifier) as _Tools;
    for (final (needed, times) in [(true, 1), (true, 1), (false, 2)]) {
      tools.read(needed: needed);
      await pumpEventQueue();
      expect(heard, times);
    }

    // A deleted tool: a window lets go of one it had picked.
    tools.clear();
    await pumpEventQueue();
    expect(heard, 3);

    // A window that asked while the list could not be read has no tools.
    tools.lose();
    await pumpEventQueue();
    expect(heard, 3);
    tools.read(needed: false);
    await pumpEventQueue();
    expect(heard, 4);

    // Signed in to it, which Settings lists though nothing needs a sign-in.
    tools.signIn();
    await pumpEventQueue();
    expect(heard, 5);
  });

  test('windows hear that the tools could be read after all', () async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        toolsListProvider.overrideWith(
          () => _Tools(() => throw StateError('unreachable')),
        ),
      ],
    );
    addTearDown(container.dispose);
    var heard = 0;
    final watch = watchToolSignIns(container, () => heard++);
    addTearDown(watch.close);
    container.listen(toolsListProvider, (_, _) {}, onError: (_, _) {});
    await pumpEventQueue();
    expect(container.read(toolsListProvider).hasError, isTrue);
    expect(heard, 0);

    (container.read(toolsListProvider.notifier) as _Tools).read(needed: false);
    await pumpEventQueue();
    expect(heard, 1);
  });

  test('the tools kept on this computer are offered when the server is out of '
      'reach', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'tide',
        name: 'Tide server',
        url: 'https://tide.invalid',
      ),
      workerManager: WorkerManager(),
    );
    // Nothing leaves the test: every request to it is answered as not found.
    api.dio.interceptors.clear();
    api.dio.httpClientAdapter = _NotFound();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        optimizedStorageServiceProvider.overrideWithValue(_KeptTools()),
      ],
    );
    addTearDown(container.dispose);
    final composer = ComposerService(container);
    for (var asked = 0; asked < 2; asked++) {
      final offered = (await composer.options()).tools;
      expect(offered.map((tool) => tool.name), contains('Ferry desk'));
      await pumpEventQueue();
    }
    expect(container.read(toolsListProvider).hasError, isFalse);
  });

  test("a tool's sign-in is begun, finished and ended over the protocol, and "
      'refused with a reason the window can say', () async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        toolSignInProvider.overrideWith(_ToolSignIns.new),
      ],
    );
    addTearDown(container.dispose);
    final composer = ComposerService(container);
    final started = await composer.beginToolSignIn(
      const ToolSignInStart(toolId: 'server:mcp:ferry'),
    );
    expect(started.approvalUrl, 'https://login.example/authorize');
    expect(
      composer
          .cancelToolSignIn(
            ToolSignInCancel(attemptId: started.attemptId),
          )
          .cancelled,
      isTrue,
    );
    final done = await composer.completeToolSignIn(
      WebSignInCallback(callbackUrl: '${started.callbackPrefix}?code=c'),
    );
    expect((done.id, done.needsSignIn), ('server:mcp:ferry', false));
    await composer.signOutTool(const ToolSignInStart(toolId: 'x'));
    expect(_ToolSignIns.signedOut, ['x']);

    for (final failure in ToolSignInFailure.values) {
      _ToolSignIns.failure = failure;
      addTearDown(() => _ToolSignIns.failure = null);
      await expectLater(
        composer.beginToolSignIn(const ToolSignInStart(toolId: 'x')),
        throwsA(
          isA<RpcError>()
              .having(
                (e) => e.code,
                'code',
                failure == ToolSignInFailure.superseded
                    ? ConduitErrorCodes.sessionExpired
                    : ConduitErrorCodes.signInFailed,
              )
              .having((e) => e.args['reason'], 'reason', failure.name),
        ),
      );
    }

    // No answer from the tool's sign-in: the account's session, or the way.
    _ToolSignIns.failure = null;
    addTearDown(() => _ToolSignIns.status = null);
    addTearDown(() => _ToolSignIns.page = false);
    for (final (status, page, code) in [
      (401, false, ConduitErrorCodes.sessionExpired),
      (401, true, ConduitErrorCodes.connectionFailed),
      (502, false, ConduitErrorCodes.connectionFailed),
    ]) {
      _ToolSignIns.status = status;
      _ToolSignIns.page = page;
      await expectLater(
        composer.beginToolSignIn(const ToolSignInStart(toolId: 'x')),
        throwsA(isA<RpcError>().having((e) => e.code, 'code', code)),
      );
    }
    // The list, read to see how it went, words its failures as its own.
    addTearDown(() => _ToolSignIns.unread = null);
    for (final (error, code) in [
      (const ApiError.network(), ConduitErrorCodes.connectionFailed),
      (const ApiError.timeout(), ConduitErrorCodes.connectionFailed),
      (
        const ApiError.authentication(statusCode: 401),
        ConduitErrorCodes.sessionExpired,
      ),
    ]) {
      _ToolSignIns.unread = error;
      await expectLater(
        composer.completeToolSignIn(const WebSignInCallback(callbackUrl: '')),
        throwsA(isA<RpcError>().having((e) => e.code, 'code', code)),
      );
    }
  });

  test("the code interpreter is offered by the window's model, whatever the app "
      'has selected', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'tide',
        name: 'Tide server',
        url: 'https://tide.invalid',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.interceptors.clear();
    api.dio.httpClientAdapter = _NotFound();
    const able = core.Model(id: 'heron', name: 'Heron');
    const plain = core.Model(
      id: 'pebble',
      name: 'Pebble',
      capabilities: {'code_interpreter': false},
    );
    const agent = core.Model(id: 'agent:loom:codex:gpt', name: 'Codex');
    final loom = TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'loom',
      systemServerId: 'loom',
      baseUrl: Uri.parse('https://tide.invalid/loom'),
    );
    var engine = 'pyodide';
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(null),
        optimizedStorageServiceProvider.overrideWithValue(_KeptTools()),
        modelsProvider.overrideWithBuild((_, _) => const [able, plain, agent]),
        foldersProvider.overrideWithBuild(
          (_, _) => const [
            Folder(id: 'loft', name: 'Loft', data: {'machine_id': 'loom'}),
            Folder(id: 'attic', name: 'Attic', data: {'machine_id': 'gone'}),
          ],
        ),
        terminalAvailableServersProvider.overrideWith((ref) async => [loom]),
        userPermissionsProvider.overrideWith(
          (ref) async => const {
            'features': {'code_interpreter': true},
          },
        ),
        backendConfigProvider.overrideWithBuild(
          (_, _) => BackendConfig(
            serverId: 'tide',
            enableCodeInterpreter: true,
            codeInterpreterEngine: engine,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    for (final selected in [null, able, plain]) {
      container.read(selectedModelProvider.notifier).set(selected);
      for (final (shown, offered, why) in [
        (able, true, 'unsupportedEngine'),
        (plain, false, 'modelUnsupported'),
      ]) {
        final options = await ComposerService(
          container,
        ).options(ComposerOptionsQuery(modelId: shown.id));
        expect(
          (options.codeInterpreter, options.codeInterpreterBlock),
          (offered, why),
          reason: '${shown.id} shown, ${selected?.id} selected',
        );
      }
    }

    // While a terminal is on, where that can be turned off. What the folder or
    // the agent runs on counts, whatever terminal the account has picked.
    engine = 'jupyter';
    container.invalidate(backendConfigProvider);
    await container.read(backendConfigProvider.future);
    for (final picked in [null, 'loom']) {
      container.read(selectedTerminalIdProvider.notifier).set(picked);
      for (final (shown, folder, offered, why) in [
        (able, null, true, picked == null ? null : 'terminalActive'),
        (able, 'loft', false, 'terminalFixed'),
        // The account can't use the folder's: its chats run on none.
        (able, 'attic', true, null),
        (agent, null, false, 'terminalFixed'),
      ]) {
        final options = await ComposerService(container)
            .options(ComposerOptionsQuery(modelId: shown.id, folderId: folder));
        expect(
          (options.codeInterpreter, options.codeInterpreterBlock),
          (offered, why),
          reason: '${shown.id} in $folder, $picked picked',
        );
      }
    }
  });

  test('of the models compared, those that search or draw alone are '
      'named', () async {
    core.Model model(String id, {bool searches = true, bool draws = true}) =>
        core.Model(
          id: id,
          name: id,
          capabilities: {'web_search': searches, 'image_generation': draws},
        );
    final hermes = hermesSyntheticModel();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        modelsProvider.overrideWithBuild(
          (_, _) => [
            model('tide'),
            model('pebble', searches: false),
            model('reed', searches: false, draws: false),
            hermes,
          ],
        ),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        backendConfigProvider.overrideWithBuild(
          (_, _) => const BackendConfig(version: '0.14.2'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final composer = ComposerService(container);
    // Its own setting decides, as this account's can't be read.
    const native = {'function_calling': 'native'};
    for (final (models, webSearch, images) in [
      (['tide', 'pebble'], ['tide'], const <String>[]),
      (['tide', 'reed'], ['tide'], ['tide']),
      (['pebble', 'reed'], const <String>[], ['pebble']),
      (['tide', 'tide'], const <String>[], const <String>[]),
      (['tide', 'gone'], const <String>[], const <String>[]),
      // Not the account's own: the send refuses the whole selection.
      ([hermes.id, 'tide', 'reed'], const <String>[], const <String>[]),
      (['tide', 'reed', hermes.id], const <String>[], const <String>[]),
    ]) {
      expect(
        await composer.comparison(
          ComparisonQuery(models: models, chatParams: native),
        ),
        ComparisonFeaturesDto(webSearch: webSearch, images: images),
        reason: '$models',
      );
    }

    // Selected still, though the server no longer lists it.
    container.read(selectedModelProvider.notifier).set(model('gone'));
    expect(
      await composer.comparison(
        const ComparisonQuery(models: ['gone', 'reed'], chatParams: native),
      ),
      const ComparisonFeaturesDto(),
    );

    // The app's open chat goes by the app's own switches.
    const open = ComparisonQuery(models: ['tide', 'reed'], openChat: true);
    container.read(webSearchEnabledProvider.notifier).set(true);
    expect(await composer.comparison(open), const ComparisonFeaturesDto());
    container
        .read(pendingOpenWebUiChatSettingsProvider.notifier)
        .replace(native);
    expect(
      await composer.comparison(open),
      const ComparisonFeaturesDto(webSearch: ['tide']),
    );
    // What the send would carry comes first, as it does there.
    expect(
      await composer.comparison(
        open.copyWith(chatParams: const {'function_calling': 'legacy'}),
      ),
      const ComparisonFeaturesDto(),
    );
    // Nor is the app's new chat a window's.
    expect(
      await composer.comparison(
        const ComparisonQuery(models: ['tide', 'reed']),
      ),
      const ComparisonFeaturesDto(),
    );
  });

  test("a window's features and call are its own model's, whatever the app has "
      'selected', () async {
    const plain = core.Model(
      id: 'pebble',
      name: 'Pebble',
      capabilities: {
        'image_generation': false,
        'web_search': false,
        'file_upload': false,
      },
    );
    const able = core.Model(id: 'tide', name: 'Tide');
    final hermes = hermesSyntheticModel();
    Future<(bool, bool, bool, {bool files, bool images})> offered(
      core.Model selected,
      core.Model? shown,
    ) async {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          reviewerModeProvider.overrideWithValue(false),
          modelsProvider.overrideWithBuild((_, _) => [plain, able, hermes]),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          userPermissionsProvider.overrideWith(
            (ref) async => const {
              'chat': {'call': false},
            },
          ),
          hermesConfigProvider.overrideWithBuild(
            (_, _) => const HermesConfig(
              enabled: true,
              baseUrl: 'https://hermes.example.test/v1',
              apiKey: 'key',
            ),
          ),
          hermesSecretsLoadingProvider.overrideWithBuild((_, _) => false),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsProvider.future);
      await container.read(userPermissionsProvider.future);
      container.read(selectedModelProvider.notifier).set(selected);
      final options = await ComposerService(
        container,
      ).options(ComposerOptionsQuery(modelId: shown?.id));
      return (
        options.imageGeneration,
        options.webSearch,
        options.voiceCall,
        files: options.attachments.files,
        images: options.attachments.images,
      );
    }

    const none = (false, false, false, files: false, images: true);
    const all = (true, true, false, files: true, images: true);
    expect(await offered(able, plain), none);
    expect(await offered(plain, able), all);
    // A Hermes turn takes neither: its agent has tools of its own.
    final (draws, searches, calls, files: _, images: _) = await offered(
      able,
      hermes,
    );
    expect((draws, searches, calls), (false, false, true));
    expect(await offered(hermes, able), all);
    // A call in a window without a model starts with the app's.
    expect((await offered(hermes, null)).$3, isTrue);
  });
}

final class _NotFound implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString('{}', 404);

  @override
  void close({bool force = false}) {}
}

final class _ToolSignIns extends ToolSignIns {
  static ToolSignInFailure? failure;
  static int? status;

  /// Whether a proxy's web page is the answer.
  static bool page = false;
  static ApiError? unread;
  static final signedOut = <String>[];

  @override
  Future<void> signOut(String toolId) async => signedOut.add(toolId);

  @override
  String? build() => null;

  @override
  Future<({String attempt, Uri signInUrl, String callback})> begin(
    String toolId,
  ) async {
    if (failure case final failure?) throw ToolSignInException(failure);
    if (status case final status?) {
      final request = RequestOptions();
      throw DioException(
        requestOptions: request,
        response: Response(
          requestOptions: request,
          statusCode: status,
          headers: Headers.fromMap({
            if (page) 'content-type': ['text/html; charset=utf-8'],
          }),
        ),
      );
    }
    return (
      attempt: 'attempt-1',
      signInUrl: Uri.parse('https://login.example/authorize'),
      callback: 'https://chat.example/callback',
    );
  }

  @override
  Future<Tool> complete(String callbackUrl) async => switch (unread) {
    final error? => throw error,
    null => const Tool(id: 'server:mcp:ferry', name: 'Ferry desk'),
  };

  @override
  bool cancel(String attempt) => attempt == 'attempt-1';
}

final class _KeptTools implements OptimizedStorageService {
  @override
  Future<List<Tool>> getLocalTools() async => const [
    Tool(id: 'ferry', name: 'Ferry desk'),
  ];

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Tools extends ToolsList {
  static List<Tool> _list({required bool needed}) => [
    Tool(id: 'server:mcp:ferry', name: 'Ferry desk', needsSignIn: needed),
  ];

  _Tools(this._read);
  final void Function() _read;

  @override
  Future<List<Tool>> build() async {
    _read();
    return _list(needed: false);
  }

  void read({required bool needed}) => state = AsyncData(_list(needed: needed));

  void signIn() => state = AsyncData([
    for (final tool in _list(needed: false)) tool.copyWith(signedIn: true),
  ]);

  void clear() => state = const AsyncData([]);

  void lose() => state = AsyncError(StateError('unreachable'), StackTrace.empty);
}
