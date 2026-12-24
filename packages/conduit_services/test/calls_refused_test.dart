@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/l10n/core_strings_locale.dart'
    show coreStringsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/call_window.dart';
import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

void main() {
  test('a call the server has switched off says so to the window', () async {
    final temporary = Directory.systemTemp.createTempSync('calls-refused');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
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
          ..models = const <String>['kiln-model']
          ..permissions = const <String, dynamic>{
            'chat': {'call': false},
          };
    addTearDown(owui.close);
    final events = EventBus();
    final turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final speech = SpeechService(
      runtime.container,
      events: events,
      voice: VoiceService(runtime.container),
    );
    addTearDown(speech.dispose);
    final calls = CallsService(
      runtime.container,
      events: events,
      turns: turns,
      ports: runtime.calls,
      speech: speech,
    );
    addTearDown(calls.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );

    final window = CallWindow(events, calls, speech);
    addTearDown(() => events.detach('window'));
    await calls.start(const CallStart(model: 'kiln-model'));
    await window.until(() => window.last?.errorKind != null);
    final state = window.last!;
    expect(state.errorKind, CallErrorKind.message);
    expect(state.refusal, isNull);
    expect(
      state.error,
      runtime.container.read(coreStringsProvider).voiceCallNotAllowed,
    );
    expect(window.listens, isEmpty);
  });
}
