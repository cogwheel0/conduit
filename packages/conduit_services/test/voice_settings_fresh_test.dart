@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider, backendConfigProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// `voice.settings` against a fake Open WebUI whose admin changes its
/// Text-to-Speech engine while the app runs.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late VoiceService voice;

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('voice-settings-fresh');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.ttsEngine = 'openai';
    accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    voice = VoiceService(runtime.container);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
  });

  test('whether the server speaks is read again each time', () async {
    // The app holds the server's config, as read since signing in.
    final api = runtime.container.read(apiServiceProvider)!;
    final held = (await api.getBackendConfig())!;
    await runtime.container
        .read(backendConfigProvider.notifier)
        .cacheForServer(held, api.serverConfig.id);
    check((await voice.settings()).serverTts).isTrue();
    // The admin turns the server's voices off (the browser's instead)
    // while the app runs, then back on.
    owui.ttsEngine = '';
    check((await voice.settings()).serverTts).isFalse();
    owui.ttsEngine = 'openai';
    check((await voice.settings()).serverTts).isTrue();
  });

  test('voices a server did not say are not an empty list', () async {
    await owui.close();
    await check(voice.voices()).throws<RpcError>(
      (e) => e
          .has((e) => e.code, 'code')
          .equals(ConduitErrorCodes.connectionFailed),
    );
  });
}
