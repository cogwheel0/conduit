import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/database/database_provider.dart'
    show
        openWebUiCertifiedDatabaseServerProvider,
        openWebUiDatabasePurgeProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeServerProvider,
        kDefaultModelWait,
        Models,
        modelsProvider,
        readOpenWebUiModelsAnew;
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

  for (final (what, late) in [
    for (final what in [
      'call',
      'message that names no model',
      'window that asks for a model',
    ])
      for (final late in [false, true]) (what, late),
  ]) {
    test('a $what goes by a new read of a list that could not be read, not by '
        'what was known before it${late ? ', also as the account\'s database '
                  'settles meanwhile' : ''}', () async {
      final settles = Completer<void>();
      if (!late) settles.complete();
      final folder = Directory.systemTemp.createTempSync('models-unread');
      addTearDown(() => folder.deleteSync(recursive: true));
      final runtime = await startTestCore(
        folder,
        overrides: [
          openWebUiDatabasePurgeProvider.overrideWithValue(
            (_) => settles.future,
          ),
        ],
      );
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

      Future<void> listed() async {
        await models.refresh(const RefreshModels(asked: true, wait: true));
        // A first read that failed is the list's own failure.
        final list = await models.list().onError(
          (_, _) => const ModelList(accountUnread: true),
        );
        if (list.accountUnread) {
          throw backendRefusal(ChatBackendNotReady.modelsUnread, model: '');
        }
        check(list.selectedId).equals('kettle-model');
      }

      Future<Object?> ask() => switch (what) {
        'call' => models.modelFor(null),
        'message that names no model' => turns.send(
          const SendTurn(text: 'Which cup?'),
        ),
        _ => listed(),
      };
      for (var tries = 0; tries < 2; tries++) {
        await check(ask()).throws<RpcError>(
          (it) => it
              .has(backendRefusalReason, 'reason')
              .equals(ChatBackendNotReady.modelsUnread),
        );
      }
      if (late) {
        final held = owui.holdModels = Completer<void>();
        owui.modelsAsked = Completer<void>();
        final last = ask();
        await owui.modelsAsked.future;
        owui
          ..modelsBroken = false
          ..holdModels = null;
        final settled = Completer<void>();
        container.listen(openWebUiCertifiedDatabaseServerProvider, (_, next) {
          if (next != null && !settled.isCompleted) settled.complete();
        });
        settles.complete();
        await settled.future;
        held.complete();
        await check(last).completes();
        return;
      }
      // A read from before still waits to be refused as the server is back: its
      // answer is not that of the new try.
      final held = owui.holdModels = Completer<void>();
      owui.modelsAsked = Completer<void>();
      final before = container
          .read(modelsProvider.notifier)
          .readAgain(asked: true);
      await owui.modelsAsked.future;
      owui
        ..modelsBroken = false
        ..holdModels = null;
      final again = readOpenWebUiModelsAnew(
        container.read,
        limit: kDefaultModelWait,
      );
      held.complete();
      check(await again).isTrue();
      await before;
      await check(ask()).completes();
    });
  }
}
