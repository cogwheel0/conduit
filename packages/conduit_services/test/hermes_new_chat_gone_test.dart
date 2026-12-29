@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';

/// Hermes makes the chat of a first message: one it never got has none, and a
/// window is told why instead of waiting for it.
void main() {
  test('a new chat\'s first message is refused with the reason when Hermes is '
      'gone, and goes out once it is back', () async {
    final temporary = Directory.systemTemp.createTempSync('hermes-gone');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final server = await FakeHermesServer.start();
    final events = EventBus();
    final hermes = HermesService(runtime.container, events: events);
    final turns = TurnsService(
      runtime.container,
      events,
      uiRequests: UiRequestsService(events),
      hermes: hermes,
    );
    addTearDown(turns.dispose);
    final drafts = DraftsService(
      runtime.container,
      temporary: turns.temporary,
      windowsPickModels: true,
      items: DraftItemsService(runtime.container),
    );
    turns.keepsSent = drafts.keepSent;
    Future<String> draft() async => (await drafts.get(const DraftRef())).text;
    await hermes.saveSettings(
      HermesSettingsEdit(baseUrl: server.baseUrl, apiKey: server.key),
    );
    final agent = Completer<String>();
    final watch = runtime.container.listen<AsyncValue<List<Model>>>(
      modelsProvider,
      (_, next) {
        final model = next.value
            ?.where((m) => m.id.startsWith('hermes:agent:'))
            .firstOrNull;
        if (model != null && !agent.isCompleted) agent.complete(model.id);
      },
      fireImmediately: true,
    );
    addTearDown(watch.close);
    final words = SendTurn(
      text: 'Which tide?',
      model: await agent.future,
      fromDraft: true,
    );
    await drafts.save(DraftSave(text: words.text));
    final port = Uri.parse(server.baseUrl).port;
    await server.close();

    await check(turns.send(words)).throws<RpcError>(
      (e) => e
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.connectionFailed)
        ..has((e) => e.args['reason'], 'reason').equals('answerFailure')
        ..has((e) => e.args['failure'], 'failure').equals('unreachable')
        ..has((e) => e.args['name'], 'name').equals('127.0.0.1')
        ..has((e) => e.args['inAnswer'], 'inAnswer').isNull(),
    );

    check(await draft()).equals(words.text);
    check(await draft(), because: 'once').equals(words.text);

    final back = await FakeHermesServer.start(port: port, key: server.key);
    addTearDown(back.close);
    check((await turns.send(words)).chatId).startsWith('local:hermes_');
    check(await draft()).isEmpty();
  });
}
