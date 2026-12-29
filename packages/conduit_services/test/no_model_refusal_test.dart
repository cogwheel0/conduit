import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show Models, activeServerProvider, modelsProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/model_refusals.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

final class _Listed extends Models {
  _Listed(this.answered);

  final bool answered;

  @override
  Future<List<Model>> build() async => const [];

  @override
  bool get openWebUiHasAnswered => answered;
}

void main() {
  test('a turn with no model says that the server\'s list was not read, and '
      'nothing of the kind once it was', () {
    for (final answered in [true, false]) {
      final container = ProviderContainer(
        overrides: [
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          isAuthenticatedProvider2.overrideWithValue(true),
          modelsProvider.overrideWith(() => _Listed(answered)),
        ],
      );
      addTearDown(container.dispose);
      check(backendRefusalReason(noModelRefusal(container, 'none')))
          .equals(answered ? null : ChatBackendNotReady.modelsUnread);
    }
  });

  for (final what in ['call', 'message that names no model']) {
    test('a $what goes by a new read of a list that could not be read, not by '
        'what was known before it', () async {
      final folder = Directory.systemTemp.createTempSync('models-unread');
      addTearDown(() => folder.deleteSync(recursive: true));
      final runtime = await startTestCore(folder);
      addTearDown(runtime.dispose);
      final container = runtime.container;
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
            ..modelsBroken = true;
      addTearDown(owui.close);
      final events = EventBus();
      final accounts = AccountsService(container, events: events);
      addTearDown(accounts.dispose);
      final auth = AuthService(container);
      addTearDown(auth.dispose);
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Lab', url: owui.url),
          force: true,
        ),
      );
      await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      await container.read(activeServerProvider.future);
      final models = ModelsService(container, events: events);
      addTearDown(models.dispose);
      final turns = TurnsService(container, events);
      addTearDown(turns.dispose);

      Future<Object?> ask() => what == 'call'
          ? models.modelFor(null)
          : turns.send(const SendTurn(text: 'Which cup?'));
      for (var tries = 0; tries < 2; tries++) {
        await check(ask()).throws<RpcError>(
          (it) => it
              .has(backendRefusalReason, 'reason')
              .equals(ChatBackendNotReady.modelsUnread),
        );
      }
      owui.modelsBroken = false;
      await check(ask()).completes();
    });
  }
}
