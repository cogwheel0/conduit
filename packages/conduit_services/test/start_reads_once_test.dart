@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show backendConfigProvider, defaultModelProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A start with a signed-in account, its window asking for all it shows, as
/// the Mac app's does.
void main() {
  // While the account settles its answers have no owner to take them, and
  // after that everything can ask at once: the answers come in either, or
  // have all come when the server tells whose account it is.
  for (final when in ['before', 'as', 'after']) {
    test(
      'one start reads the server settings and its voices once, answered $when the account settles',
      () async {
        final temporary = Directory.systemTemp.createTempSync('start-reads');
        addTearDown(() => temporary.deleteSync(recursive: true));
        final preferences = InMemoryKeyValueStore();
        final secureStore = InMemorySecureKeyValueStore();
        Future<CoreRuntime> start() => startTestCore(
          temporary,
          preferences: preferences,
          secureStore: secureStore,
        );
        final owui =
            await FakeOwuiAuthServer.start(
                users: const {
                  'ada@example.com': (
                    id: 'user-ada',
                    name: 'Ada',
                    password: 'pw-ada',
                  ),
                },
              )
              ..models = const ['kettle-model']
              ..version = '0.14.3'
              ..accountFeatures = const {
                'enable_calendar': true,
                'enable_channels': true,
                'enable_memories': true,
              };
        addTearDown(owui.close);

        final before = await start();
        try {
          final accounts = AccountsService(
            before.container,
            events: EventBus(),
          );
          addTearDown(accounts.dispose);
          await accounts.add(
            AddAccount(
              server: ServerDraft(name: 'Lab', url: owui.url),
              force: true,
            ),
          );
          final auth = AuthService(before.container);
          addTearDown(auth.dispose);
          await auth.loginWithPassword(
            const PasswordLogin(
              username: 'ada@example.com',
              password: 'pw-ada',
            ),
          );
        } finally {
          await before.dispose();
        }

        owui.requests.clear();
        final answer = Completer<void>();
        if (when == 'after') owui.holdConfig = answer;
        final known = Completer<void>();
        if (when == 'before') owui.holdSessionCheck = known;
        final runtime = await start();
        addTearDown(runtime.dispose);
        final services = ProtocolServices(
          events: EventBus(),
          system: SystemService(
            paths: testDaemonPaths,
            platform: 'macos',
            daemonVersion: '0.0.0-test',
            requestStop: (_) => fail('nothing here stops the host'),
          ),
          ports: ProtocolHostPorts(window: runtime.window),
        )..attach(runtime.container);
        addTearDown(services.dispose);
        addTearDown(services.closeTransports);
        addTearDown(runtime.beginShutdown);
        final pipe = StreamChannelController<String>(sync: true);
        final session = services.openSession(pipe.local, sessionId: 'main');
        addTearDown(session.close);
        unawaited(session.listen());
        final window = json_rpc.Peer(pipe.foreign);
        addTearDown(window.close);
        unawaited(window.listen());
        await window.sendRequest(
          ConduitMethods.systemHandshake,
          HandshakeRequest(
            protocolVersion: kConduitProtocolVersion,
            clientName: 'test',
            clientVersion: '0.0.0',
            windowKind: WindowKind.main,
            locale: 'en',
          ).toJson(),
        );
        await window.sendRequest(ConduitMethods.accountsList);
        final asked = Future.wait([
          for (final method in const [
            ConduitMethods.authStatus,
            ConduitMethods.directList,
            ConduitMethods.hermesSettings,
            ConduitMethods.serversStatus,
            ConduitMethods.systemCapabilities,
            ConduitMethods.settingsInterface,
            ConduitMethods.modelsList,
            ConduitMethods.terminalServers,
            ConduitMethods.notesList,
          ])
            window.sendRequest(method, <String, Object?>{}),
        ]);
        final settled = Completer<void>();
        final watch = runtime.container.listen(
          openWebUiCertifiedDatabaseServerProvider,
          (_, server) {
            if (server != null && !settled.isCompleted) settled.complete();
          },
          fireImmediately: true,
        );
        if (when == 'before') {
          final answered = Completer<void>();
          final settings = runtime.container.listen(backendConfigProvider, (
            _,
            config,
          ) {
            if (config.value != null && !answered.isCompleted) {
              answered.complete();
            }
          }, fireImmediately: true);
          await answered.future;
          settings.close();
          await pumpEventQueue();
          known.complete();
        }
        await settled.future;
        watch.close();
        await pumpEventQueue();
        answer.complete();
        await asked;
        await runtime.container.read(defaultModelProvider.future);
        await pumpEventQueue();

        int reads(String path) =>
            owui.requests.where((request) => request == 'GET $path').length;
        expect(reads('/api/v1/audio/config'), 1);
        expect(reads('/api/v1/audio/voices'), 1);
        // The suggestions, the server's status and its default model ask on
        // their own, unless a read under way answers them.
        expect(reads('/api/config'), lessThanOrEqualTo(4));

        // Settings › Voice reads anew.
        await window.sendRequest(ConduitMethods.voiceSettings);
        expect(reads('/api/v1/audio/voices'), 2);
      },
    );
  }
}
