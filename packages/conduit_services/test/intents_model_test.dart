@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show selectedModelProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

void main() {
  test('Ask Conduit goes to the Default Model, as New Chat does, whatever was '
      'picked in another chat', () async {
    final home = Directory.systemTemp.createTempSync('intents-model');
    addTearDown(() => home.deleteSync(recursive: true));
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
          ..models = const ['usual', 'kestrel', 'owl'];
    addTearDown(owui.close);
    final runtime = await startTestCore(home);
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
    services.attach(runtime.container);
    await services.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await services.auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final opened = Completer<void>();
    final store = runtime.container.listen(appDatabaseProvider, (_, store) {
      if (store != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    addTearDown(store.close);
    await opened.future;
    await services.coreSettings.set(
      const AppSettingsPatch(defaultModel: 'owl'),
    );
    // Chosen just now, it is selected too; the pick comes after that.
    await pumpEventQueue();
    await services.models.select('kestrel', chatId: 'another');
    check(runtime.container.read(selectedModelProvider)?.id).equals('kestrel');
    check((await services.models.list()).selectedId).equals('owl');

    final pipe = StreamChannelController<String>(sync: true);
    final session = services.openSession(pipe.local, sessionId: 'shortcuts');
    unawaited(session.listen());
    final client = json_rpc.Peer(pipe.foreign);
    unawaited(client.listen());
    addTearDown(client.close);
    await client.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.main,
        locale: 'en',
      ).toJson(),
    );
    await client.sendRequest(
      ConduitMethods.intentsAsk,
      const IntentAsk(text: 'Who calls at night?', timeoutMs: 20000).toJson(),
    );
    check(owui.chats.completions.single['model']).equals('owl');
  });
}
