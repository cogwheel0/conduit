@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart' show BoolChecks, CoreChecks, check;
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart' show NativeDatabase;
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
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
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart'
    show DirectModelId;
import 'package:conduit_core/features/hermes/models/hermes_bot.dart'
    show kHermesBotTitleMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        HermesConfigController,
        hermesCapabilitiesProvider,
        hermesConnectionGenerationProvider,
        hermesConfigProvider,
        hermesSecretsLoadingProvider;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/network/unanswered.dart' show UnansweredRequest;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show ToolsList, toolsListProvider;
import 'package:conduit_core/features/tools/tool_sign_in.dart'
    show ToolSignInException, ToolSignInFailure;
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tool_sign_in_watch.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_openai.dart';
import 'support/core.dart';

/// What the composer holds and draws on, past the protocol: its draft kept
/// per chat, a message's mentions in Open WebUI's wire format, an upload's
/// retry advice, and the queue's answers in a chat with nothing running.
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
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(null),
        optimizedStorageServiceProvider.overrideWithValue(_KeptTools()),
        modelsProvider.overrideWithBuild((_, _) => const [able, plain]),
        userPermissionsProvider.overrideWith(
          (ref) async => const {
            'features': {'code_interpreter': true},
          },
        ),
        backendConfigProvider.overrideWithBuild(
          (_, _) => const BackendConfig(
            serverId: 'tide',
            enableCodeInterpreter: true,
            codeInterpreterEngine: 'pyodide',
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
  });

  test(
    'Send Link says what it could not read, and whether it is a video',
    () async {
      // No Open WebUI account to read it (Direct, Hermes, signed out).
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWithValue(null)],
      );
      addTearDown(container.dispose);
      final composer = ComposerService(container);

      final notALink = await composer.sendLink('  ftp://example.com/tides ');
      expect(notALink.url, 'ftp://example.com/tides');
      expect(notALink.error, 'invalidUrl');
      expect(notALink.youtube, isFalse);
      expect(notALink.attachment, isNull);

      final video = await composer.sendLink('https://youtu.be/tide-clock');
      expect(video.youtube, isTrue);
      expect(video.error, 'failed');
      expect(video.attachment, isNull);
    },
  );

  test(
    'a Hermes model is offered no files or images where its connection '
    "takes none from here: the composer's uploads go to Open WebUI",
    () async {
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWithValue(null)],
      );
      addTearDown(container.dispose);
      container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel());
      final options = await ComposerService(
        container,
      ).options(ComposerOptionsQuery(modelId: hermesSyntheticModel().id));
      expect(options.attachments.files, isFalse);
      expect(options.attachments.images, isFalse);
      expect(options.attachments.serverFiles, isFalse);
      expect(options.hermesFiles, isFalse);
    },
  );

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

  test(
    'placeholder follows the addressed model and a known Hermes bot only',
    () async {
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWithValue(null)],
      );
      addTearDown(container.dispose);
      final now = DateTime.utc(2026);
      final service = ComposerService(
        container,
        readChat: (id) async {
          if (id == 'unread') throw StateError('unavailable');
          return markNativeHermesConversation(
            Conversation(
              id: id,
              title: 'Chat',
              createdAt: now,
              updatedAt: now,
              metadata: {
                kHermesBotTitleMetadataKey: id == 'blank'
                    ? '   '
                    : '  Field   Guide ',
              },
            ),
          );
        },
      );
      Future<String?> hint({String? chat, String? model}) async =>
          (await service.options(
            ComposerOptionsQuery(chatId: chat, modelId: model),
          )).placeholderName;
      expect(await hint(), isNull);
      container
          .read(selectedModelProvider.notifier)
          .set(const core.Model(id: 'tide', name: 'Tide  Table'));
      expect(await hint(model: 'tide'), 'Tide Table');
      expect(await hint(model: 'missing'), isNull);
      expect(await hint(chat: 'unread'), isNull);
      container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel());
      expect(await hint(chat: 'bot'), 'Field Guide');
      final agent = await hint(model: hermesSyntheticModel().id);
      expect(await hint(chat: 'blank'), agent);
      expect(agent, isNotNull);
      // A new chat that shows no model is no agent's.
      expect(await hint(), isNull);
    },
  );

  group('a Hermes chat on a Desktop Gateway', () {
    Future<ComposerOptions> optionsWith(Map<String, dynamic> capabilities) {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(_DesktopGateway.new),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => HermesCapabilities.fromJson(capabilities),
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel());
      return ComposerService(
        container,
      ).options(ComposerOptionsQuery(modelId: hermesSyntheticModel().id));
    }

    test('is offered files and images where the gateway takes them, and '
        'says they go to it', () async {
      final options = await optionsWith(const {
        'desktop_gateway': true,
        'desktop_uploads': true,
      });
      expect(options.attachments.files, isTrue);
      expect(options.attachments.images, isTrue);
      expect(options.attachments.serverFiles, isFalse);
      expect(options.hermesFiles, isTrue);
      expect(options.chatInFolder, isFalse);
    });

    test("another model's options do not wait for the gateway", () async {
      final asked = Completer<HermesCapabilities>();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(_DesktopGateway.new),
          hermesCapabilitiesProvider.overrideWith((ref) => asked.future),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(() {
        if (!asked.isCompleted) {
          asked.complete(HermesCapabilities.fromJson(const {}));
        }
      });
      var answered = false;
      unawaited(
        ComposerService(container).options().then((_) => answered = true),
      );
      await pumpEventQueue();
      expect(answered, isTrue);
    });

    test('says nothing of where files go once another gateway is in use '
        'than the one asked', () async {
      final asked = Completer<HermesCapabilities>();
      final started = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(_DesktopGateway.new),
          hermesCapabilitiesProvider.overrideWith((ref) {
            if (!started.isCompleted) started.complete();
            return asked.future;
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel());
      final options = ComposerService(
        container,
      ).options(ComposerOptionsQuery(modelId: hermesSyntheticModel().id));
      // The first gateway is being asked.
      await started.future;
      // A switch to another gateway while the first is asked.
      container.read(hermesConnectionGenerationProvider.notifier).bump();
      asked.complete(
        HermesCapabilities.fromJson(const {
          'desktop_gateway': true,
          'desktop_uploads': true,
        }),
      );
      final answered = await options;
      expect(answered.attachmentRoute, isNull);
      expect(answered.hermesFiles, isNull);
    });

    test('is offered none on an older gateway', () async {
      final options = await optionsWith(const {
        'desktop_gateway': true,
        'desktop_uploads': false,
        'desktop_uploads_known': true,
      });
      expect(options.attachments.files, isFalse);
      expect(options.attachments.images, isFalse);
      expect(options.hermesFiles, isFalse);
    });

    test('a gateway that could not say is not known to take none', () async {
      final options = await optionsWith(const {'desktop_gateway': true});
      expect(options.hermesFiles, isNull);
    });
  });

  test("the composer's options never read a chat once another account took "
      'charge', () async {
    var primary = const PrimaryAccountRef(
      PrimaryAccountKind.openWebUi,
      'server-ada',
    );
    final listed = Completer<void>();
    final asked = Completer<void>();
    final reads = <String>[];
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        primaryAccountProvider.overrideWith((ref) => primary),
        secureStorageProvider.overrideWithValue(
          _HeldSecureStore(asked, listed.future),
        ),
        loadConversationProvider.overrideWith((ref, id) async {
          reads.add(id);
          throw StateError('not kept here');
        }),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    final options = ComposerService(container)
        .options(const ComposerOptionsQuery(chatId: 'chat-ada'));
    // The MCP servers are still being read when another account takes
    // charge.
    await asked.future;
    primary = const PrimaryAccountRef(
      PrimaryAccountKind.openWebUi,
      'server-bo',
    );
    container.invalidate(primaryAccountProvider);
    container.read(primaryAccountProvider);
    listed.complete();
    await expectLater(
      options,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(reads, isEmpty, reason: "Ada's chat was read for Bo");
  });

  test(
    'a picker requests its own page and the # menu stays independent',
    () async {
      final api = _HeldKnowledgeApi()..answered.complete();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          primaryAccountProvider.overrideWith(
            (ref) => const PrimaryAccountRef(
              PrimaryAccountKind.openWebUi,
              'server-ada',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final composer = ComposerService(container);
      final page = await composer.knowledge(' tide ', page: 2);
      expect(page.items.single.id, 'tide-2');
      expect(page.total, 21);
      final menu = await composer.knowledge('tide');
      expect(menu.items.single.id, 'kb-ada');
      expect(menu.total, isNull);
      await expectLater(
        composer.knowledge('tide', page: 0),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
    },
  );

  test('a search never answers once another account took charge', () async {
    var primary = const PrimaryAccountRef(
      PrimaryAccountKind.openWebUi,
      'server-ada',
    );
    final api = _HeldKnowledgeApi();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        primaryAccountProvider.overrideWith((ref) => primary),
      ],
    );
    addTearDown(container.dispose);
    final composer = ComposerService(container);
    final found = Future.wait([
      for (final page in [null, 2])
        expectLater(
          composer.knowledge('tide', page: page),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        ),
    ]);
    await api.asked.future;
    primary = const PrimaryAccountRef(
      PrimaryAccountKind.openWebUi,
      'server-bo',
    );
    container.invalidate(primaryAccountProvider);
    container.read(primaryAccountProvider);
    api.answered.complete();
    await found;
  });

  test(
    'Send Link never answers once another account took charge while it read',
    () async {
      var primary = const PrimaryAccountRef(
        PrimaryAccountKind.openWebUi,
        'server-ada',
      );
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          primaryAccountProvider.overrideWith((ref) => primary),
        ],
      );
      addTearDown(container.dispose);
      final composer = ComposerService(container);

      final asked = composer.sendLink('https://example.org/tides');
      // Another account takes charge before the read comes back.
      primary = const PrimaryAccountRef(
        PrimaryAccountKind.openWebUi,
        'server-bo',
      );
      container.invalidate(primaryAccountProvider);
      container.read(primaryAccountProvider);

      await expectLater(
        asked,
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
              .having((e) => e.args['reason'], 'reason', 'account'),
        ),
      );
    },
  );

  test('mentions go out in Open WebUI\'s wire format', () {
    const text = 'Ask @Riley in #garden with \$Plain English';
    final wire = composerWireText(text, const <ComposerMentionDto>[
      ComposerMentionDto(
        start: 4,
        end: 10,
        id: 'u-1',
        label: 'Riley',
        idType: 'U',
      ),
      ComposerMentionDto(
        start: 27,
        end: 41,
        id: 'plain-english',
        label: 'Plain English',
        kind: MentionKind.skill,
      ),
    ], model: null);
    expect(
      wire,
      'Ask <@U:u-1|Riley> in #garden with <\$plain-english|Plain English>',
    );
    // A range outside the text is left out rather than cutting it short.
    expect(
      composerWireText('hi', const <ComposerMentionDto>[
        ComposerMentionDto(start: 1, end: 9, id: 'x', label: 'x'),
      ], model: null),
      'hi',
    );
  });

  test('a failed upload says whether and when to try again', () {
    DioException dio(DioExceptionType type) => DioException(
      requestOptions: RequestOptions(path: '/api/v1/files/'),
      type: type,
    );
    expect(
      uploadRetryArgs(dio(DioExceptionType.connectionError), 1)['retry'],
      'offline',
    );
    expect(
      uploadRetryArgs(dio(DioExceptionType.receiveTimeout), 1)['retry'],
      'indeterminate',
    );
    final refused = uploadRetryArgs(dio(DioExceptionType.badResponse), 2);
    expect(refused['retry'], 'retryable');
    expect(int.parse(refused['retryAfterMs']!), inInclusiveRange(10000, 11000));
    expect(
      uploadRetryArgs(dio(DioExceptionType.badResponse), 4)['retry'],
      'exhausted',
    );
    check(refused.containsKey('httpsOnly')).isFalse();

    // Sent on from http to https, a file is not tried a second time.
    final sentOn = RequestOptions(path: 'http://chat.example/api/v1/files/');
    final needsHttps = DioException.badResponse(
      statusCode: 301,
      requestOptions: sentOn,
      response: Response<void>(
        requestOptions: sentOn,
        statusCode: 301,
        headers: Headers.fromMap({
          'location': ['https://chat.example/api/v1/files/'],
        }),
      ),
    );
    // A LibreChat server has no page of addresses to change.
    for (final openWebUi in [true, false]) {
      final args = uploadRetryArgs(needsHttps, 1, openWebUi: openWebUi);
      check(args['retry']).equals('exhausted');
      check(args['httpsOnly']).equals(openWebUi ? 'true' : null);
    }
    check(
      uploadRetryArgs(
        const LibreChatApiException(message: 'refused', needsHttps: true),
        1,
      )['retry'],
    ).equals('exhausted');
    // Never sent, a file for LibreChat waits, however often it was tried.
    check(
      uploadRetryArgs(
        const LibreChatApiException(
          message: 'away',
          unanswered: UnansweredRequest.neverSent,
        ),
        4,
      )['retry'],
    ).equals('offline');
    // LibreChat may have it: only the user sends it again.
    check(
      uploadRetryArgs(
        const LibreChatApiException(
          message: 'late',
          unanswered: UnansweredRequest.mayHaveArrived,
        ),
        1,
      )['retry'],
    ).equals('indeterminate');
  });

  test("a draft asked for under one account is not the next one's", () async {
    var account = Object();
    final chat = Completer<Conversation>();
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        loadConversationProvider.overrideWith((ref, id) => chat.future),
      ],
    );
    addTearDown(container.dispose);
    final drafts = DraftsService(container, temporary: TemporaryChats());
    final saving = drafts.save(const DraftSave(chatId: 'chat-1', text: ''));
    account = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    chat.completeError(StateError('that account has left'));
    await expectLater(
      saving,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  test('unsent text in a stored chat the server has not made yet is kept, and '
      'follows the chat once it is made', () async {
    // Runs once a chat's id was looked up, before what was found is told.
    Future<void> Function()? onLookedUp;
    final db = AppDatabase(
      NativeDatabase.memory().interceptWith(
        _AfterLookup(() {
          final run = onLookedUp;
          onLookedUp = null;
          return run?.call();
        }),
      ),
    );
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        selectedModelProvider.overrideWithValue(null),
        // Reading one there says nothing of it, and may look like a session
        // that ended.
        loadConversationProvider.overrideWith(
          (ref, id) => fail('asked the server for $id'),
        ),
      ],
    );
    addTearDown(container.dispose);
    const id = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
    final rows = ChatBlobMapper.blobToRows(
      chatId: id,
      title: 'Herons',
      createdAt: 1,
      updatedAt: 1,
      blob: const {'title': 'Herons'},
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
    final drafts = DraftsService(container, temporary: TemporaryChats());

    final saved = await drafts.save(
      const DraftSave(chatId: id, text: 'And egrets?'),
    );
    expect(saved.stored, isTrue);
    expect((await drafts.get(const DraftRef(chatId: id))).text, 'And egrets?');

    // It takes the server's id at any moment, and a window may still name it
    // by the id it had.
    late final Future<void> moved;
    final outside = Zone.current;
    onLookedUp = () {
      // Not from the zone of the lookup, whose transaction it would join.
      moved = outside.run(
        () => IdRemapper(db).remapChat(
          localId: id,
          serverId: 'chat-herons',
          serverCreatedAt: 1,
          serverUpdatedAt: 1,
        ),
      );
      return pumpEventQueue();
    };
    final during = await drafts.save(
      const DraftSave(chatId: id, text: 'And egrets?'),
    );
    expect(during.stored, isTrue);
    await moved;
    expect((await drafts.get(const DraftRef(chatId: id))).text, 'And egrets?');
  });

  test(
    '# is offered only where the send takes context: not to a Direct '
    'model on this computer, with an Open WebUI account all the same',
    () async {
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
      final temporary = Directory.systemTemp.createTempSync('composer-context');
      final runtime = await startTestCore(
        temporary,
        overrides: [apiServiceProvider.overrideWithValue(api)],
      );
      final provider = await FakeOpenAi.start();
      addTearDown(() async {
        await provider.close();
        await runtime.dispose();
        temporary.deleteSync(recursive: true);
      });
      final container = runtime.container;
      final composer = ComposerService(container);
      container
          .read(selectedModelProvider.notifier)
          .set(const core.Model(id: 'tide-notes', name: 'Tide notes'));
      final server = await composer.options();
      expect(server.context, isTrue);
      expect(server.chatInFolder, isTrue);
      final direct = DirectService(container);
      await direct.setPreferred(preferred: true);
      final saved = await direct.save(
        DirectConnectionEdit(
          name: 'Tide provider',
          kind: DirectKind.openai,
          baseUrl: provider.baseUrl,
          manualModelIds: const <String>['tide-model'],
        ),
      );
      final directId = DirectModelId.encode(
        saved.connections.single.id,
        'tide-model',
      );
      // The connection's model, once the model list has it.
      final listed = Completer<void>();
      final subscription = container.listen<AsyncValue<List<core.Model>>>(
        modelsProvider,
        (_, next) {
          if (next.value?.any((m) => m.id == directId) == true &&
              !listed.isCompleted) {
            listed.complete();
          }
        },
        fireImmediately: true,
      );
      await listed.future;
      subscription.close();
      final own = await composer.options(
        ComposerOptionsQuery(modelId: directId),
      );
      expect(own.context, isFalse);
      // Its chats stay on this device: no account to keep them is signed in.
      expect(own.chatInFolder, isFalse);
    },
  );

  group('with a direct connection', () {
    late Directory temporary;
    late CoreRuntime runtime;
    late FakeOpenAi provider;
    late String modelId;

    setUpAll(() async {
      temporary = Directory.systemTemp.createTempSync('composer-test');
      runtime = await startTestCore(temporary);
      provider = await FakeOpenAi.start();
      final direct = DirectService(runtime.container);
      await direct.setPreferred(preferred: true);
      await direct.save(
        DirectConnectionEdit(
          name: 'Fake',
          kind: DirectKind.openai,
          baseUrl: provider.baseUrl,
          manualModelIds: const <String>['fake-model'],
        ),
      );
      // The connection's model, once the model list has it.
      final listed = Completer<core.Model>();
      final subscription = runtime.container
          .listen<AsyncValue<List<core.Model>>>(modelsProvider, (_, next) {
            final model = next.value
                ?.where((m) => m.metadata?['directProfileName'] == 'Fake')
                .firstOrNull;
            if (model != null && !listed.isCompleted) listed.complete(model);
          }, fireImmediately: true);
      modelId = (await listed.future).id;
      subscription.close();
      await ModelsService(runtime.container).select(modelId);
    });

    tearDownAll(() async {
      await provider.close();
      await runtime.dispose();
      temporary.deleteSync(recursive: true);
    });

    test("a coding agent's composer offers no Compare and no effort of its "
        'own', () async {
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(
            const core.Model(id: 'agent:bench:codex:gpt-5.1', name: 'Codex'),
            allowHidden: true,
          );
      addTearDown(() => ModelsService(runtime.container).select(modelId));
      final agent = await ComposerService(runtime.container).options(
        const ComposerOptionsQuery(modelId: 'agent:bench:codex:gpt-5.1'),
      );
      expect(agent.agentChat, isTrue);
      expect(agent.ownEffortControl, isTrue);
      expect(agent.compareModels, isFalse);
      // A window's chat that shows no model is not that agent's.
      final none = await ComposerService(
        runtime.container,
        readChat: (id) async => Conversation(
          id: id,
          title: 'Tide tables',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      ).options(const ComposerOptionsQuery(chatId: 'c-tides'));
      expect(none.agentChat, isFalse);
      expect(none.ownEffortControl, isFalse);

      // A composer that shows another model (a temporary chat, where no
      // agent answers) is offered that model's options, as its turn goes
      // to it.
      final shown = await ComposerService(runtime.container)
          .options(ComposerOptionsQuery(modelId: modelId));
      expect(shown.agentChat, isFalse);
      expect(shown.ownEffortControl, isFalse);

      await ModelsService(runtime.container).select(modelId);
      final plain = await ComposerService(runtime.container).options();
      expect(plain.agentChat, isFalse);
      expect(plain.ownEffortControl, isFalse);
    });

    test("the account's Auto-Send counts for its own models, this device's for "
        'the rest, and neither for one nobody finds', () async {
      final composer = ComposerService(runtime.container);
      for (final (id, account) in [
        ('agent:bench:codex:gpt-5.1', true),
        (modelId, false),
        ('gone', null),
      ]) {
        final options = await composer.options(
          ComposerOptionsQuery(modelId: id),
        );
        expect(options.accountAutoSend, account, reason: id);
      }

      final settings = CoreSettingsService(runtime.container);
      expect(settings.get().voiceAutoSendFinal, isFalse);
      // The next tests share this container.
      addTearDown(
        () => settings.set(const AppSettingsPatch(voiceAutoSendFinal: false)),
      );
      await settings.set(const AppSettingsPatch(voiceAutoSendFinal: true));
      expect(settings.get().voiceAutoSendFinal, isTrue);
    });

    test('a draft is kept per chat, and a new chat\'s per folder', () async {
      // A chat kept on this computer, to keep a draft under.
      final turns = TurnsService(runtime.container, EventBus());
      addTearDown(turns.dispose);
      final chatId = (await turns.send(
        SendTurn(model: modelId, text: 'Hello there'),
      )).chatId;
      final drafts = DraftsService(
        runtime.container,
        temporary: TemporaryChats(),
      );
      expect((await drafts.get(const DraftRef())).text, isEmpty);
      await drafts.save(const DraftSave(text: 'Half a thought'));
      await drafts.save(
        const DraftSave(folderId: 'garden', text: 'For the garden'),
      );
      await drafts.save(DraftSave(chatId: chatId, text: 'In that chat'));
      expect((await drafts.get(const DraftRef())).text, 'Half a thought');
      expect(
        (await drafts.get(const DraftRef(folderId: 'garden'))).text,
        'For the garden',
      );
      final chat = await drafts.get(DraftRef(chatId: chatId));
      expect(chat.text, 'In that chat');
      expect(chat.stored, isTrue);
      // Kept by the database, so a new service (a relaunch) reads it back.
      final again = DraftsService(
        runtime.container,
        temporary: TemporaryChats(),
      );
      expect((await again.get(const DraftRef())).text, 'Half a thought');
      // Cleared by saving nothing.
      await again.save(const DraftSave(text: ''));
      expect((await again.get(const DraftRef())).text, isEmpty);
      // Steering is Hermes's (a Desktop Gateway): another chat declines it,
      // and the text stays with the window.
      final steer = await turns.steer(
        SteerTurn(chatId: chatId, text: 'Faster'),
      );
      expect(steer.accepted, isFalse);
      expect(steer.uncertain, isFalse);
      // A chat that is gone keeps none.
      final gone = await drafts.save(
        const DraftSave(chatId: 'direct-local:gone', text: 'Nowhere'),
      );
      expect(gone.stored, isFalse);
      // A temporary chat keeps none.
      final temp = await drafts.save(
        const DraftSave(chatId: 'local:temp-1', text: 'Gone with the chat'),
      );
      expect(temp.stored, isFalse);
      expect(
        (await drafts.get(const DraftRef(chatId: 'local:temp-1'))).stored,
        isFalse,
      );
    });

    test(
      'a chat with nothing running has nothing queued, and takes nothing',
      () async {
        final turns = TurnsService(runtime.container, EventBus());
        addTearDown(turns.dispose);
        final state = turns.queueGet('direct-local:chat-1');
        expect(state.drafts, isEmpty);
        expect(state.offer, isFalse);
        expect(
          () => turns.queueAdd(
            const QueueAdd(chatId: 'direct-local:chat-1', text: 'Later'),
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.notFound,
            ),
          ),
        );
      },
    );
  });
}

/// A secure store whose reads (the MCP servers' list among them) wait for
/// [listed]; [asked] marks the first read.
final class _HeldSecureStore extends InMemorySecureKeyValueStore {
  _HeldSecureStore(this.asked, this.listed);

  final Completer<void> asked;
  final Future<void> listed;

  @override
  Future<String?> read({required String key}) async {
    if (!asked.isCompleted) asked.complete();
    await listed;
    return super.read(key: key);
  }
}

/// Ada's server, whose knowledge search answers once [answered] completes;
/// [asked] marks the search reaching it.
final class _HeldKnowledgeApi extends ApiService {
  _HeldKnowledgeApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-ada',
          name: 'Ada server',
          url: 'https://ada.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final asked = Completer<void>();
  final answered = Completer<void>();

  @override
  Future<WorkspacePagedResponse<WorkspaceKnowledgeSummary>>
  getWorkspaceKnowledge({
    String? query,
    String? viewOption,
    String? source,
    int page = 1,
  }) async {
    if (!asked.isCompleted) asked.complete();
    await answered.future;
    return WorkspacePagedResponse(
      items: [
        WorkspaceKnowledgeSummary(
          id: '$query-$page',
          name: 'Tide charts',
          userId: 'ada',
        ),
      ],
      total: 21,
    );
  }

  @override
  Future<List<Map<String, dynamic>>> searchKnowledgeBases({
    String? query,
    String? viewOption,
    int? page,
  }) async {
    if (!asked.isCompleted) asked.complete();
    await answered.future;
    return const <Map<String, dynamic>>[
      {'id': 'kb-ada', 'name': 'Tide tables'},
    ];
  }
}

final class _DesktopGateway extends HermesConfigController {
  @override
  HermesConfig build() =>
      const HermesConfig(enabled: true, mode: HermesBackendMode.desktopGateway);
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

/// Runs [then] after a read of the ids chats took since, before its result.
final class _AfterLookup extends QueryInterceptor {
  _AfterLookup(this.then);
  final Future<void>? Function() then;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('sync_meta')) await then();
    return rows;
  }
}
