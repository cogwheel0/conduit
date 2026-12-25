import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/integrations/personal_connection_edits.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

// The server's Interface defaults (Open WebUI 0.13), which a GET merges
// under the account's own `ui` unless it asks `raw=true`.
const _defaults = <String, dynamic>{
  'chatBubble': false,
  'memory': true,
  'system': 'Answer in short sentences.',
  'pinnedModels': <String>['model-house'],
  'notificationSound': false,
  'params': <String, dynamic>{
    'temperature': 0.4,
    'model_controls': <String, dynamic>{
      'model-house': <String, dynamic>{'effort': 'low'},
    },
  },
  'toolServers': <dynamic>[
    <String, dynamic>{
      'url': 'https://tools.example.test',
      'info': <String, dynamic>{'id': 'house-tools', 'name': 'House tools'},
    },
  ],
  'terminalServers': <dynamic>[
    <String, dynamic>{'url': 'https://shell.example.test', 'enabled': false},
  ],
};

FakeUserSettingsServer _server() => FakeUserSettingsServer(<String, dynamic>{
  'ui': <String, dynamic>{'theme': 'dark'},
})..interfaceDefaults = _defaults;

ApiService _api(FakeUserSettingsServer server) {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'defaults-server',
      name: 'Defaults server',
      url: 'https://example.test',
    ),
    workerManager: WorkerManager(),
    authToken: 'account-a',
  );
  api.dio.httpClientAdapter = server;
  return api;
}

/// Answers every read in [server]'s place with [page].
class _Proxy implements HttpClientAdapter {
  _Proxy(this.server);

  final FakeUserSettingsServer server;
  String page = '';
  String contentType = 'text/plain';

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => options.method == 'GET'
      ? ResponseBody.fromString(
          page,
          200,
          headers: {
            Headers.contentTypeHeader: [contentType],
          },
        )
      : server.fetch(options, requestStream, cancelFuture);

  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> _storedUi(FakeUserSettingsServer server) =>
    server.settings['ui'] as Map<String, dynamic>;

void main() {
  test('a system prompt write stores the prompt and none of the defaults; '
      'cleared, the default prompt is in effect again', () async {
    final server = _server();
    final api = _api(server);

    final saved = (await api.updateUserSystemPrompt('Be playful.'))!;

    check(_storedUi(server))
        .deepEquals({'theme': 'dark', 'system': 'Be playful.'});
    check(saved.systemPrompt).equals('Be playful.');
    check(saved.memoryEnabled).isTrue();
    check(saved.pinnedModelIds).deepEquals(['model-house']);

    final cleared = (await api.updateUserSystemPrompt(null))!;

    check(_storedUi(server)).deepEquals({'theme': 'dark'});
    check(cleared.systemPrompt).equals('Answer in short sentences.');
  });

  test('a reasoning effort write stores the effort and none of the '
      'defaults', () async {
    final server = _server();

    final saved = (await _api(server).updateUserReasoningEffort('high'))!;

    check(_storedUi(server)).deepEquals({'theme': 'dark'});
    check(server.settings['params'])
        .isA<Map<String, dynamic>>()
        .deepEquals({'reasoning_effort': 'high'});
    check(saved.reasoningEffort).equals('high');
    check(saved.systemPrompt).equals('Answer in short sentences.');
    check(saved.pinnedModelIds).deepEquals(['model-house']);
  });

  test('a write whose read back fails says it was saved without passing the '
      "account's own settings as the ones in effect", () async {
    final server = _server()..failGetsAfterPost = true;

    final saved = await _api(server).updateUserMemoryEnabled(false);

    check(_storedUi(server)).deepEquals({'theme': 'dark', 'memory': false});
    check(saved).isNull();
  });

  test('a write is not made of what a proxy answers in the server\'s place',
      () async {
    final server = _server();
    final proxy = _Proxy(server);
    final api = _api(server)..dio.httpClientAdapter = proxy;

    for (final (page, type) in [
      ('<html>Sign in</html>', 'text/plain'),
      ('', 'text/plain'),
      ('{"detail": "Service Unavailable"}', 'application/json'),
      ('{}', 'application/json'),
    ]) {
      proxy
        ..page = page
        ..contentType = type;
      await check(
        because: page,
        api.updateUserMemoryEnabled(false),
      ).throws<DioException>();
    }
    check(_storedUi(server)).deepEquals({'theme': 'dark'});
    check(server.log.where((request) => request.method == 'POST')).isEmpty();
  });

  test('an empty answer is no settings, and a new account\'s null reads as '
      'none, with the defaults or without', () async {
    final server = _server();
    final proxy = _Proxy(server);
    final api = _api(server)..dio.httpClientAdapter = proxy;

    for (final read in [api.getUserSettings, api.getRawUserSettings]) {
      for (final type in ['application/json', 'text/plain']) {
        proxy
          ..page = ''
          ..contentType = type;
        await check(read()).throws<DioException>();
      }
      proxy
        ..page = 'null'
        ..contentType = 'application/json';
      check(await read()).isEmpty();
    }
  });

  test('a memory write stores the switch and none of the defaults', () async {
    final server = _server();

    final saved = (await _api(server).updateUserMemoryEnabled(false))!;

    check(_storedUi(server)).deepEquals({'theme': 'dark', 'memory': false});
    check(saved.memoryEnabled).isFalse();
    check(saved.systemPrompt).equals('Answer in short sentences.');
  });

  test(
    'a notification write stores the switch and none of the defaults',
    () async {
      final server = _server();

      final saved = (await _api(server)
          .updateUserNotificationSettings(notificationEnabled: true))!;

      check(_storedUi(server))
          .deepEquals({'theme': 'dark', 'notificationEnabled': true});
      check(saved.notificationEnabled).equals(true);
      check(saved.notificationSound).equals(false);
    },
  );

  test(
    'a pinned models write stores the pins and none of the defaults',
    () async {
      final server = _server();

      final saved = (await _api(server)
          .updateUserPinnedModels(['model-mine']))!;

      check(_storedUi(server)).deepEquals({
        'theme': 'dark',
        'pinnedModels': ['model-mine'],
      });
      check(saved.pinnedModelIds).deepEquals(['model-mine']);
      check(saved.memoryEnabled).isTrue();
    },
  );

  test('a model control pick stores the pick and none of the default '
      'parameters or picks; the default picks stay in effect', () async {
    final server = _server();
    // Legacy root parameters stay behind the server's default ones.
    server.settings['params'] = <String, dynamic>{'temperature': 0.9};
    final api = _api(server);

    final choices = (await api.updateUserModelControlChoice(
      modelId: 'model-mine',
      controlKey: 'effort',
      value: 'high',
    ))!;

    check(_storedUi(server)).deepEquals({
      'theme': 'dark',
      'params': {
        'model_controls': {
          'model-mine': {'effort': 'high'},
        },
      },
    });
    check(choices).deepEquals({
      'model-house': {'effort': 'low'},
      'model-mine': {'effort': 'high'},
    });
    check(
      openWebUiGlobalParamsFromSettings(
        await api.getUserSettings(),
      )!['temperature'],
    ).equals(0.4);
  });

  test('a personal connection edit stores the edited list as shown and none '
      'of the other defaults; the default terminals stay in effect', () async {
    final server = _server();

    final write = await _api(server).editPersonalConnections(
      PersonalConnectionKind.toolServer,
      AddPersonalConnection(<String, dynamic>{
        'url': 'https://mine.example.test',
        'info': <String, dynamic>{'id': 'my-tools', 'name': 'My tools'},
      }),
    );

    check(_storedUi(server).keys.toSet()).deepEquals({'theme', 'toolServers'});
    check(
      (_storedUi(server)['toolServers'] as List).map((e) => e['info']['id']),
    ).deepEquals(['house-tools', 'my-tools']);
    check(write.before.map((e) => e['info']['id'])).deepEquals(['house-tools']);
    check(effectivePersonalServerList(write.settings, 'terminalServers'))
        .deepEquals(_defaults['terminalServers'] as List);
  });

  test('a whole-settings write stores only what its caller changed: a key '
      'it dropped is reset, and a default that changed after its read is '
      'not stored', () async {
    final server = _server();
    (server.settings['ui'] as Map<String, dynamic>)['system'] = 'Mine.';
    final api = _api(server);
    final inEffect = await api.getUserSettings();
    server.interfaceDefaults = {..._defaults, 'chatBubble': true};
    final ui = Map<String, dynamic>.of(inEffect['ui'] as Map<String, dynamic>)
      ..['notificationEnabled'] = true
      ..remove('system');

    await api.updateUserSettings({...inEffect, 'ui': ui}, edited: inEffect);

    check(_storedUi(server))
        .deepEquals({'theme': 'dark', 'notificationEnabled': true});
  });

  test('a default parameter edit keeps the default parameters in effect over '
      'legacy root ones, and returns them', () async {
    final server = _server();
    server.settings['params'] = <String, dynamic>{'temperature': 0.9};
    final api = _api(server);

    final document = (await api.updateUserDefaultParams(
      set: const <String, dynamic>{'top_p': 0.5},
    ))!;

    final inEffect = openWebUiGlobalParamsFromSettings(
      await api.getUserSettings(),
    )!;
    check(inEffect['temperature']).equals(0.4);
    check(inEffect['top_p']).equals(0.5);
    check(openWebUiGlobalParamsFromSettings(document)!['temperature'])
        .equals(0.4);
  });

  test('a personal connection edit saved while another client changes the '
      'list is not reported as rejected', () async {
    final server = _server()..gateFirstPost();
    final write = _api(server).editPersonalConnections(
      PersonalConnectionKind.toolServer,
      AddPersonalConnection(<String, dynamic>{
        'url': 'https://mine.example.test',
        'info': <String, dynamic>{'id': 'my-tools', 'name': 'My tools'},
      }),
    );
    await server.postEntered.future;
    final ui = server.settings['ui'] as Map<String, dynamic>;
    ui['toolServers'] = <dynamic>[
      ...ui['toolServers'] as List,
      <String, dynamic>{
        'url': 'https://other.example.test',
        'info': <String, dynamic>{'id': 'other-tools', 'name': 'Other'},
      },
    ];
    server.releasePost.complete();

    final saved = await write;

    check(saved.after.map((e) => e['info']['id']))
        .deepEquals(['house-tools', 'my-tools']);
    check(
      effectivePersonalServerList(
        saved.settings,
        'toolServers',
      ).map((e) => e['info']['id']),
    ).deepEquals(['house-tools', 'my-tools', 'other-tools']);
  });

  test('a terminal selection stores the terminal list it changed and none of '
      'the other defaults', () async {
    final server = _server();

    await TerminalService(_api(server))
        .updateDirectTerminalSelection('https://shell.example.test');

    check(_storedUi(server)).deepEquals({
      'theme': 'dark',
      'terminalServers': [
        {'url': 'https://shell.example.test', 'enabled': true},
      ],
    });
  });
}
