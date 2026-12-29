@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show captureChatSendOwner;
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

final _call = FutureProvider<VoiceCallEligibility>(
  (ref) => resolveVoiceCallEligibility(ref, newChat: true),
);

/// The models after a switch of account, when the next one's can't be read.
void main() {
  test('the models are the account\'s own, or none', () async {
    final temporary = Directory.systemTemp.createTempSync('switch-models');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui.models = const ['harbor-model'];
    final accounts = AccountsService(container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    final models = ModelsService(container);
    Future<String> signIn(String email, String password) async {
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Lab', url: owui.url),
          force: true,
        ),
      );
      await auth.loginWithPassword(
        PasswordLogin(username: email, password: password),
      );
      return (await accounts.list()).activeAccountId!;
    }

    Future<List<String>> listed() async => [
      for (final model in (await models.list()).models) model.id,
    ];

    owui.modelsBroken = true;
    final bob = await signIn('bob@example.com', 'pw-bob');
    owui.modelsBroken = false;
    await signIn('ada@example.com', 'pw-ada');
    expect(await listed(), ['harbor-model']);

    // Ada's own again: a read that fails leaves them.
    owui.modelsBroken = true;
    await models.refresh(const RefreshModels());
    await container.read(modelsProvider.notifier).readAgain(asked: true);
    expect(await listed(), ['harbor-model']);

    await accounts.switchTo(AccountRef(accountId: bob));
    await expectLater(listed(), throwsA(anything));
    expect(container.read(modelsProvider).value, isNull);
    expect((await container.read(_call.future)).canStart, isFalse);
    expect(
      await takeModelForSend(
        container,
        captureChatSendOwner(container),
        stillSends: () => true,
      ),
      ModelForSend.unread,
    );

    owui.modelsBroken = false;
    await container.read(modelsProvider.notifier).readAgain(asked: true);
    expect(await listed(), ['harbor-model']);
  });
}
