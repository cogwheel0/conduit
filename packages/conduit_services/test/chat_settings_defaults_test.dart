@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        keepOpenWebUiUserSettings,
        openWebUiChatSettingsAccessProvider,
        openWebUiSettingsOwnerKey,
        openWebUiUserSettingsCacheProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show ToolsList, toolsListProvider;
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart'
    show OpenWebUiChatSettingsAccess;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// `chatSettings.*` with `accountDefaults`: the account's default parameters
/// for every chat, kept in `ui.params`.
void main() {
  late FakeUserSettingsServer server;
  late ProviderContainer container;
  late ApiService api;

  setUp(() {
    server = FakeUserSettingsServer(<String, dynamic>{
      'ui': <String, dynamic>{
        'theme': 'dark',
        'params': <String, dynamic>{
          'temperature': 0.3,
          'seed': 11,
          'model_controls': <String, dynamic>{
            'model-a': <String, dynamic>{'effort': 'low'},
          },
        },
      },
    });
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'defaults',
        name: 'Defaults',
        url: 'https://example.test',
      ),
      workerManager: WorkerManager(),
      authToken: 'account-a',
    );
    api.dio.httpClientAdapter = server;
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => OpenWebUiChatSettingsAccess.all,
        ),
        currentUserProvider2.overrideWith(
          (ref) => const User(
            id: 'user-1',
            username: 'ava',
            email: 'ava@example.com',
            name: 'Ava',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    keepOpenWebUiUserSettings(container, api);
  });

  test('Settings › Chats on the desktop reads the tools again as it opens, as '
      'a sign-in can have changed in the web app', () async {
    var reads = 0;
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        toolsListProvider.overrideWith(() => _Tools(() => reads++)),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(toolsListProvider.future);
    final options = await CoreSettingsService(container).quickPills();
    check(options.options.map((o) => o.targetId)).contains('tides');
    check(reads).equals(1);
  });

  test('Quick Actions list Image Generation only where it is switched on', () async {
    for (final on in [true, false]) {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          defaultModelProvider.overrideWith((ref) async => null),
          openWebUiImageGenerationSwitchedOnProvider.overrideWithValue(on),
        ],
      );
      addTearDown(container.dispose);
      final options = await CoreSettingsService(container).quickPills();
      check(options.options.map((o) => o.kind))
          .deepEquals(['web', if (on) 'image']);
    }
  });

  test('an unavailable model record is distinct from a missing one', () async {
    final settings = CoreSettingsService(container);
    const model = ModelPromptRef(modelId: 'elm');
    var status = 503;
    api.dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          handler.reject(
            DioException.badResponse(
              statusCode: status,
              requestOptions: request,
              response: Response<void>(
                requestOptions: request,
                statusCode: status,
              ),
            ),
          );
        },
      ),
    );
    await expectLater(
      settings.modelPrompt(model),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.connectionFailed)
            .having((e) => e.args['reason'], 'reason', 'fetchFailed'),
      ),
    );
    status = 404;
    final missing = await settings.modelPrompt(model);
    check(missing.editable).isFalse();
    check(missing.writable).isFalse();
    await expectLater(
      settings.setModelPrompt(const ModelPromptEdit(modelId: 'elm')),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'missingRecord'),
      ),
    );
  });

  test(
    'a readable model without write access reports readOnly on save',
    () async {
      final settings = CoreSettingsService(container);
      api.dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            expect(request.method, 'GET');
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: request,
                statusCode: 200,
                data: {'id': 'elm', 'write_access': false},
              ),
            );
          },
        ),
      );
      final result = await settings.modelPrompt(
        const ModelPromptRef(modelId: 'elm'),
      );
      expect(result.editable, isTrue);
      expect(result.writable, isFalse);
      await expectLater(
        settings.setModelPrompt(const ModelPromptEdit(modelId: 'elm')),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'readOnly'),
        ),
      );
    },
  );

  test("of two prompts saved for a model the last one goes out last, and one that "
      "is written isn't told as failed", () async {
    final settings = CoreSettingsService(container);
    final saved = <String>[];
    var reads = 0;
    final first = Completer<void>();
    api.dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) async {
          if (request.method == 'GET' && request.path.contains('/model')) {
            // Nothing can be read once the last one is saved.
            if (++reads == 1) await first.future;
            if (saved.length == 2) {
              return handler.reject(
                DioException.connectionError(requestOptions: request, reason: ''),
              );
            }
          } else if (request.method == 'POST') {
            saved.add(jsonEncode(request.data));
          }
          handler.resolve(
            Response<Map<String, dynamic>>(
              requestOptions: request,
              statusCode: 200,
              data: {
                'id': 'elm',
                'write_access': true,
                'params': <String, dynamic>{},
              },
            ),
          );
        },
      ),
    );
    Future<ModelPrompt> save(String prompt) => settings.setModelPrompt(
      ModelPromptEdit(modelId: 'elm', prompt: prompt),
    );
    final one = save('Be curt.');
    final two = save('Be kind.');
    first.complete();
    await one;
    await expectLater(
      two,
      throwsA(
        isA<RpcError>().having((e) => e.args['written'], 'written', 'true'),
      ),
    );
    check(saved).length.equals(2);
    check(saved.last).contains('Be kind.');
  });

  test('the form shows the defaults saved in ui.params, without a system '
      'prompt', () async {
    final state = await ChatSettingsService(container)
        .get(const ChatSettingsQuery(accountDefaults: true));

    check(state.accountDefaults).isTrue();
    check(state.entry).equals(ChatSettingsEntry.editor);
    check(state.canEditSystemPrompt).isFalse();
    final temperature = state.parameters.firstWhere(
      (f) => f.key == 'temperature',
    );
    check(temperature.mode).equals(ChatSettingMode.custom);
    check(temperature.text).equals('0.3');
    check(state.parameters.firstWhere((f) => f.key == 'top_p').mode)
        .equals(ChatSettingMode.inherit);
  });

  test('a save writes only what changed into ui.params, keeping the model '
      'controls, and a field set back to the default is removed', () async {
    final told = <String>[];
    final events = EventBus()
      ..attach('window', (event) => told.add(event.event));
    final state = await ChatSettingsService(container, events: events).save(
      const ChatSettingsEdit(
        accountDefaults: true,
        fields: <ChatSettingFieldEdit>[
          ChatSettingFieldEdit(
            key: 'temperature',
            mode: ChatSettingMode.custom,
            text: '0.8',
          ),
          ChatSettingFieldEdit(key: 'seed', mode: ChatSettingMode.inherit),
          ChatSettingFieldEdit(
            key: 'system',
            mode: ChatSettingMode.custom,
            text: 'Ignored here.',
          ),
        ],
      ),
    );

    check(state.saved).isTrue();
    check(told).deepEquals([ConduitEvents.settingsInterfaceChanged]);
    // A turn admitted while the server cannot be reached carries the
    // defaults just saved, not the ones the account had before.
    final cached = container
        .read(openWebUiUserSettingsCacheProvider)
        .recall(openWebUiSettingsOwnerKey(container, api)!);
    check(cached?.params['temperature']).equals(0.8);
    check(cached?.params.containsKey('seed')).equals(false);
    check(server.settings['ui'] as Map<String, dynamic>)
        .deepEquals(<String, dynamic>{
          'theme': 'dark',
          'params': <String, dynamic>{
            'temperature': 0.8,
            'model_controls': <String, dynamic>{
              'model-a': <String, dynamic>{'effort': 'low'},
            },
          },
        });
  });

  test('a save whose read back fails leaves offline turns no copy made up from '
      'it', () async {
    final cache = container.read(openWebUiUserSettingsCacheProvider);
    final owner = openWebUiSettingsOwnerKey(container, api)!;
    (server.settings['ui'] as Map<String, dynamic>)['system'] =
        'Answer briefly.';
    server.failGetsAfterPost = true;

    final state = await ChatSettingsService(container).save(
      const ChatSettingsEdit(
        accountDefaults: true,
        fields: <ChatSettingFieldEdit>[
          ChatSettingFieldEdit(
            key: 'temperature',
            mode: ChatSettingMode.custom,
            text: '0.8',
          ),
          ChatSettingFieldEdit(key: 'seed', mode: ChatSettingMode.inherit),
        ],
      ),
    );

    check(state.saved).isTrue();
    check(cache.recall(owner)).isNull();
  });
}

final class _Tools extends ToolsList {
  _Tools(this._read);
  final void Function() _read;

  @override
  Future<List<Tool>> build() async => const [
    Tool(id: 'tides', name: 'Tide tables'),
  ];

  @override
  Future<bool> refresh() async {
    _read();
    return true;
  }
}
