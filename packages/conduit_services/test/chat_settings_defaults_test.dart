@TestOn('vm')
library;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show openWebUiChatSettingsAccessProvider;
import 'package:conduit_core/models/openwebui_chat_settings.dart'
    show OpenWebUiChatSettingsAccess;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// `chatSettings.*` with `accountDefaults`: the account's default parameters
/// for every chat, kept in `ui.params`.
void main() {
  late FakeUserSettingsServer server;
  late ProviderContainer container;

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
    final api = ApiService(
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
      ],
    );
    addTearDown(container.dispose);
  });

  test('the form shows the defaults saved in ui.params, without a system '
      'prompt', () async {
    final state = await ChatSettingsService(
      container,
    ).get(const ChatSettingsQuery(accountDefaults: true));

    expect(state.accountDefaults, isTrue);
    expect(state.entry, ChatSettingsEntry.editor);
    expect(state.canEditSystemPrompt, isFalse);
    final temperature = state.parameters.firstWhere(
      (f) => f.key == 'temperature',
    );
    expect(temperature.mode, ChatSettingMode.custom);
    expect(temperature.text, '0.3');
    expect(
      state.parameters.firstWhere((f) => f.key == 'top_p').mode,
      ChatSettingMode.inherit,
    );
  });

  test('a save writes only what changed into ui.params, keeping the model '
      'controls, and a field set back to the default is removed', () async {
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
          ChatSettingFieldEdit(
            key: 'system',
            mode: ChatSettingMode.custom,
            text: 'Ignored here.',
          ),
        ],
      ),
    );

    expect(state.saved, isTrue);
    expect(server.settings['ui'], <String, dynamic>{
      'theme': 'dark',
      'params': <String, dynamic>{
        'temperature': 0.8,
        'model_controls': <String, dynamic>{
          'model-a': <String, dynamic>{'effort': 'low'},
        },
      },
    });
  });
}
