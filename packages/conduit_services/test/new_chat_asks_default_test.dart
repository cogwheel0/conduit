@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show restoreDefaultModel;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart'
    show CoreSettingsService;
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
    // Written behind it.
    final kept = app.read(optimizedStorageServiceProvider);
    while ((await kept.getLocalDefaultModel())?.id != 'shared-model') {
      await pumpEventQueue();
    }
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

  for (final (what, breaks) in [
    ('does not say', () => owui.configBroken = true),
    ("does not give the account's settings", () {
      owui.settingsBroken = true;
      owui.defaultModels = ['model-openWebUi'];
    }),
  ]) {
    for (final phone in [false, true]) {
      test('the known default stays where the server $what, on '
          '${phone ? 'the phones' : 'the Mac'}', () async {
        breaks();
        owui.requests.clear();
        phone ? await restoreDefaultModel(all.app) : await newChat();
        check(owui.requests).contains('GET /api/config');
        check(await shown()).equals('shared-model');
        check(knownDefaultModel(all.app.read)?.id).equals('shared-model');
        final kept = all.app.read(optimizedStorageServiceProvider);
        check((await kept.getLocalDefaultModel())?.id).equals('shared-model');
      });
    }
  }

  test('a default that is known, and not kept on the device yet, stays where the '
      'server does not say', () async {
    await pumpEventQueue();
    await all.app
        .read(optimizedStorageServiceProvider)
        .saveLocalDefaultModel(null);
    owui.configBroken = true;
    await restoreDefaultModel(all.app);
    check(await shown()).equals('shared-model');
    check(knownDefaultModel(all.app.read)?.id).equals('shared-model');
  });

  test("Quick Actions offer the new default's filters, and nothing is asked or "
      'selected for them', () async {
    owui.modelFilters['model-openWebUi'] = ['tide-words'];
    await all.app.read(modelsProvider.notifier).refresh();
    // Worked out anew with the list: New Chat asks nothing while it is.
    await pumpEventQueue();
    await all.app.read(defaultModelProvider.future);
    Future<Iterable<String?>> offered() async {
      final pills = await CoreSettingsService(all.app).quickPills();
      return pills.options
          .map((it) => it.targetId)
          .where((id) => id == 'tide-words');
    }

    check(await offered()).isEmpty();
    owui.defaultModels = ['model-openWebUi'];
    await newChat();
    await all.services.models.select(all.models[Backend.hermes]!);
    owui.requests.clear();
    check(await offered()).deepEquals(['tide-words']);
    check(owui.requests).not((it) => it.contains('GET /api/config'));
    check(await shown()).equals(all.models[Backend.hermes]);
  });

  test('a model that was added as the default is listed, and a folder of the '
      'account goes by it', () async {
    owui
      ..models = ['model-openWebUi', 'shared-model', 'model-added']
      ..defaultModels = ['model-added'];
    await newChat();
    final list = await all.services.models.list();
    check(list.models.map((it) => it.id)).contains('model-added');
    check(list.selectedId).equals('model-added');
    await all.services.models.select(all.models[Backend.hermes]!);
    check((await folderChatsModel(all.app))?.id).equals('model-added');
  });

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
