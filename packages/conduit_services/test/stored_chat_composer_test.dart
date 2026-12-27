@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// What a window hears of a chat the server keeps, asked in its own order:
/// the chat's models, then the composer's options for the one they name.
void main() {
  test('a stored chat offers what its own model takes, whatever the app has '
      'selected', () async {
    final temporary = Directory.systemTemp.createTempSync('stored-chat');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final app = runtime.container;
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    )..models = const ['gpt-5', 'gpt-6'];
    addTearDown(owui.close);
    final events = EventBus();
    final accounts = AccountsService(app, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(app);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await app.read(activeServerProvider.future);
    final opened = Completer<void>();
    app.listen(appDatabaseProvider, (_, next) {
      if (next != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    await opened.future;
    final services = ProtocolServices(
      events: events,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: await WindowPorts.open()),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    services.attach(app);
    // Compare Models is an Advanced feature.
    await app
        .read(appSettingsProvider.notifier)
        .setAdvancedFeaturesEnabled(true);
    final models = await app.read(modelsProvider.future);
    await app.read(userPermissionsProvider.future);
    final over = Completer<void>();
    events.tap((event, _, payload) {
      if (event == ConduitEvents.turnFinished && !over.isCompleted) {
        over.complete();
      }
    });
    final sent = await services.turns.send(
      const SendTurn(text: 'Herons?', model: 'gpt-5'),
    );
    await over.future;

    final shared =
        jsonDecode(
              File(
                '../conduit_core/test/fixtures/stored_chat_composer.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final expected = shared['options'] as Map<String, dynamic>;
    // None is selected after a start, and another by a new chat.
    for (final selected in <String?>[null, 'gpt-6', 'gpt-5']) {
      app
          .read(selectedModelProvider.notifier)
          .set(models.where((model) => model.id == selected).firstOrNull);
      final list = await services.models.list(
        ModelListQuery(chatId: sent.chatId),
      );
      expect({
        'models': [
          for (final model in list.models) {'id': model.id, 'name': model.name},
        ],
        'selectedId': list.selectedId,
      }, shared['list']);
      final options = await services.composer.options(
        ComposerOptionsQuery(chatId: sent.chatId, modelId: list.selectedId),
      );
      final answer = jsonDecode(jsonEncode(options)) as Map<String, dynamic>;
      expect(
        {for (final key in expected.keys) key: answer[key]},
        expected,
        reason: 'with $selected selected in the app',
      );
    }
  });
}
