@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/models_service.dart' show folderChatsModel;
import 'package:test/test.dart';

import 'support/online.dart';
import 'support/every_backend.dart';
import 'support/fake_owui_auth_server.dart';

/// On the Mac New Chat asks the account's server for its default once more: an
/// administrator can have named another since Conduit started.
void main() {
  late EveryBackend all;
  late FakeOwuiAuthServer owui;

  setUp(() async {
    all = await EveryBackend.start(
      mac: true,
      saysOnline: true,
      before: (owuis) =>
          owuis[Backend.openWebUi]!.defaultModels = ['shared-model'],
    );
    owui = all.owuis[Backend.openWebUi]!;
    final app = all.app;
    final heard = Completer<void>();
    final watch = app.listen(defaultModelProvider, (_, _) {
      if (knownDefaultModel(app.read) != null && !heard.isCompleted) {
        heard.complete();
      }
    }, fireImmediately: true);
    await heard.future;
    watch.close();
    await app.read(defaultModelProvider.future);
  });

  Future<String?> shown() async =>
      (await all.services.models.list()).selectedId;

  /// New Chat, until the server has answered what that asked, if it [asks].
  Future<void> newChat({bool asks = true}) async {
    final asked = Completer<void>();
    final answer = owui.holdConfig = Completer<void>();
    owui.onRequest = (it) {
      if (it == 'GET /api/config' && !asked.isCompleted) asked.complete();
    };
    await all.services.models.refresh(const RefreshModels(newChat: true));
    if (asks) await asked.future;
    owui.onRequest = null;
    // The same question, which is out still.
    final answered = asks ? askServersDefaultAgain(all.app.read) : null;
    answer.complete();
    await answered;
    await pumpEventQueue();
  }

  test('another default is the one New Chat is on, once it is asked', () async {
    check(await shown()).equals('shared-model');
    var told = 0;
    all.events.attach('window', (e) {
      if (e.event == ConduitEvents.modelsChanged) told++;
    });
    await newChat();
    check(told).equals(0);

    owui.defaultModels = ['model-openWebUi'];
    check(await shown()).equals('shared-model');
    await newChat();
    check(told).isGreaterThan(0);
    check(await shown()).equals('model-openWebUi');
  });

  test(
    'a model picked by hand stays, and a folder of the account goes by the new '
    'default',
    () async {
      await all.services.models.select(all.models[Backend.hermes]!);
      owui.defaultModels = ['model-openWebUi'];
      await newChat();
      check(await shown()).equals(all.models[Backend.hermes]);
      check((await folderChatsModel(all.app))?.id).equals('model-openWebUi');
    },
  );

  test(
    'without a connection, or with a Default Model set, nothing is asked and '
    'nothing changes',
    () async {
      owui.defaultModels = ['model-openWebUi'];
      await all.app.setOnline(false);
      await pumpEventQueue();
      owui.requests.clear();
      await newChat(asks: false);
      check(owui.requests).isEmpty();
      check(await shown()).equals('shared-model');

      await all.app
          .read(appSettingsProvider.notifier)
          .setDefaultModel('shared-model');
      await all.app.setOnline(true);
      await pumpEventQueue();
      check(await askServersDefaultAgain(all.app.read)).isFalse();
      check(await shown()).equals('shared-model');
    },
  );

  test('what is known is shown until the server answers, and New Chat pressed '
      'again meanwhile joins that question', () async {
    owui.defaultModels = ['model-openWebUi'];
    final answer = owui.holdConfig = Completer<void>();
    await all.services.models.refresh(const RefreshModels(newChat: true));
    final asked = askServersDefaultAgain(all.app.read);
    check(askServersDefaultAgain(all.app.read)).identicalTo(asked);
    check(await shown()).equals('shared-model');
    answer.complete();
    check(await asked).isTrue();
    check(await shown()).equals('model-openWebUi');
  });
}
