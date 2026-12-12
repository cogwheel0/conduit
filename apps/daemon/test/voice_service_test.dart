@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduitd/conduitd.dart';
import 'package:conduitd/src/local_whisper.dart';
import 'package:test/test.dart';

import '../../../packages/conduit_services/test/support/fake_owui_auth_server.dart';
import 'support/runtime.dart';

/// Speech jobs against a fake Open WebUI with two synthetic users: a job's
/// text belongs to the account it was made under, and is never spoken
/// through the next one's server or session.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late VoiceService voice;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('voice-test');
    runtime = await startTestRuntime(temporary);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    accounts = AccountsService(runtime.container, events: EventBus());
    auth = AuthService(runtime.container);
    voice = VoiceService(
      runtime.container,
      local: WhisperTranscriber(Directory('${temporary.path}/whisper')),
    );
  });

  tearDownAll(() async {
    accounts.dispose();
    await owui.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Future<void> signInAs(String email, String password) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Fake', url: owui.url),
      ),
    );
    final snapshot = await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
    );
    expect(snapshot.isAuthenticated, isTrue, reason: email);
  }

  test('a job made under one account is not spoken under the next', () async {
    await signInAs('ada@example.com', 'pw-ada');
    final job = await voice.speak(
      const VoiceSpeak(text: 'Words Ada wrote', voice: 'alloy'),
    );
    await signInAs('bob@example.com', 'pw-bob');

    await expectLater(
      voice.audio(job.jobId),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    expect(owui.requests.where((r) => r.contains('/audio/speech')), isEmpty);
  });

  test('whether the server speaks is read again each time', () async {
    owui.ttsEngine = 'openai';
    await signInAs('ada@example.com', 'pw-ada');
    // The app holds the server's config, as read since signing in.
    final api = runtime.container.read(apiServiceProvider)!;
    final held = (await api.getBackendConfig())!;
    await runtime.container
        .read(backendConfigProvider.notifier)
        .cacheForServer(held, api.serverConfig.id);
    expect((await voice.settings()).serverTts, isTrue);
    // The admin turns the server's voices off (the browser's instead)
    // while the app runs, then back on.
    owui.ttsEngine = '';
    expect((await voice.settings()).serverTts, isFalse);
    owui.ttsEngine = 'openai';
    expect((await voice.settings()).serverTts, isTrue);
  });
}
