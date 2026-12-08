import 'package:checks/checks.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:test/test.dart';

ApiService _api(FakeUserSettingsServer server) {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'interface-settings',
      name: 'Interface settings',
      url: 'https://example.test',
    ),
    workerManager: WorkerManager(),
    authToken: 'account-a',
  );
  api.dio.httpClientAdapter = server;
  return api;
}

void main() {
  test('Interface switches are saved under ui where the web client keeps '
      'them, nested title.auto keeping the rest of title and ui', () async {
    final server = FakeUserSettingsServer(<String, dynamic>{
      'ui': <String, dynamic>{
        'theme': 'dark',
        'title': <String, dynamic>{'prompt': 'Name it'},
        'chatBubble': true,
      },
    });

    final saved = await _api(server).updateUserInterfaceSettings(
      const InterfaceSettingsChange(
        switches: <InterfaceSwitch, bool>{
          InterfaceSwitch.titleAutoGenerate: false,
          InterfaceSwitch.autoTags: false,
          InterfaceSwitch.chatBubble: false,
        },
        chatDirection: ChatTextDirection.rightToLeft,
        imageCompressionSize: (width: 1024, height: null),
      ),
    );

    check(server.settings['ui'] as Map<String, dynamic>).deepEquals({
      'theme': 'dark',
      'title': {'prompt': 'Name it', 'auto': false},
      'chatBubble': false,
      'autoTags': false,
      'chatDirection': 'RTL',
      'imageCompressionSize': {'width': 1024, 'height': ''},
    });
    check(saved[InterfaceSwitch.titleAutoGenerate]).isFalse();
    check(saved[InterfaceSwitch.autoTags]).isFalse();
    check(saved[InterfaceSwitch.autoFollowUps]).isTrue();
    check(saved.chatDirection).equals(ChatTextDirection.rightToLeft);
    check(saved.imageCompressionSize).equals((width: 1024, height: null));
  });

  test('the account default parameters are edited in ui.params, keeping '
      'the model controls and the rest of the settings', () async {
    final server = FakeUserSettingsServer(<String, dynamic>{
      'ui': <String, dynamic>{
        'theme': 'dark',
        'params': <String, dynamic>{
          'temperature': 0.2,
          'seed': 7,
          'model_controls': <String, dynamic>{
            'model-a': <String, dynamic>{'effort': 'high'},
          },
        },
      },
    });

    final saved = (await _api(server).updateUserDefaultParams(
      set: const <String, dynamic>{'temperature': 0.9, 'top_p': 0.5},
      remove: const <String>['seed'],
    ))!;

    check(server.settings['ui'] as Map<String, dynamic>).deepEquals({
      'theme': 'dark',
      'params': {
        'temperature': 0.9,
        'top_p': 0.5,
        'model_controls': {
          'model-a': {'effort': 'high'},
        },
      },
    });
    check((saved['ui'] as Map)['params'] as Map).deepEquals({
      'temperature': 0.9,
      'top_p': 0.5,
      'model_controls': {
        'model-a': {'effort': 'high'},
      },
    });
  });

  test('an account with only the legacy root params keeps its untouched '
      'defaults when one is changed', () async {
    final server = FakeUserSettingsServer(<String, dynamic>{
      'params': <String, dynamic>{'temperature': 0.3, 'seed': 11},
      'ui': <String, dynamic>{'theme': 'dark'},
    });

    await _api(server).updateUserDefaultParams(
      set: const <String, dynamic>{'temperature': 0.9},
    );

    check(
      (server.settings['ui'] as Map<String, dynamic>)['params'] as Map,
    ).deepEquals({'temperature': 0.9, 'seed': 11});
  });

  test("the server's Interface defaults are never written back as the "
      "account's own choices", () async {
    final server = FakeUserSettingsServer(<String, dynamic>{
      'ui': <String, dynamic>{'theme': 'dark'},
    })..interfaceDefaults = <String, dynamic>{'chatBubble': false};
    final api = _api(server);

    final saved = await api.updateUserInterfaceSettings(
      const InterfaceSettingsChange(
        switches: <InterfaceSwitch, bool>{InterfaceSwitch.widescreenMode: true},
      ),
      serverDefaults: const <String, dynamic>{'chatBubble': false},
    );
    await api.updateUserDefaultParams(
      set: const <String, dynamic>{'temperature': 0.5},
    );

    check(server.settings['ui'] as Map<String, dynamic>).deepEquals({
      'theme': 'dark',
      'widescreenMode': true,
      'params': {'temperature': 0.5},
    });
    // What applies still shows the server's default.
    check(saved[InterfaceSwitch.chatBubble]).isFalse();
  });

  group('a default changed keeps the legacy root params', () {
    for (final (name, stored) in <(String, Object?)>[
      ('when ui.params is absent', _absent),
      ('when ui.params is null', null),
      ('when ui.params is not an object', 'broken'),
    ]) {
      test(name, () async {
        final server = FakeUserSettingsServer(<String, dynamic>{
          'params': <String, dynamic>{'temperature': 0.3, 'seed': 11},
          'ui': <String, dynamic>{
            'theme': 'dark',
            if (!identical(stored, _absent)) 'params': stored,
          },
        });

        await _api(server).updateUserDefaultParams(
          set: const <String, dynamic>{'temperature': 0.9},
        );

        check(
          (server.settings['ui'] as Map<String, dynamic>)['params'] as Map,
        ).deepEquals({'temperature': 0.9, 'seed': 11});
        check(
          server.settings['params'] as Map,
        ).deepEquals({'temperature': 0.3, 'seed': 11});
      });
    }

    test('but an object in ui.params is what applies', () async {
      final server = FakeUserSettingsServer(<String, dynamic>{
        'params': <String, dynamic>{'temperature': 0.3, 'seed': 11},
        'ui': <String, dynamic>{
          'params': <String, dynamic>{'top_p': 0.5},
        },
      });

      await _api(server).updateUserDefaultParams(
        set: const <String, dynamic>{'temperature': 0.9},
      );

      check(
        (server.settings['ui'] as Map<String, dynamic>)['params'] as Map,
      ).deepEquals({'top_p': 0.5, 'temperature': 0.9});
    });
  });
}

const Object _absent = Object();
