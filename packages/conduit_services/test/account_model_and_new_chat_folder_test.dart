import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The folder new chats go to says the model of a window's new chat, and the
/// window asks for that itself: the account's own model stays as it is, also
/// after an account change, which looks at every open chat.
void main() {
  for (final switched in [false, true]) {
    test('the account\'s model stays as New Chats Go To changes'
        '${switched ? ', after another account was used' : ''}', () async {
      final home = Directory.systemTemp.createTempSync('account-model');
      addTearDown(() => home.deleteSync(recursive: true));
      final runtime = await startTestCore(home);
      addTearDown(runtime.dispose);
      final app = runtime.container;
      final owui = await FakeOwuiAuthServer.start(
        users: const {
          'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
          'bo@example.com': (id: 'user-bo', name: 'Bo', password: 'pw-bo'),
        },
      );
      addTearDown(owui.close);
      owui
        ..models = const ['usual', 'boats-model']
        ..folders = const [
          {
            'id': 'boats',
            'name': 'Boats',
            'data': {
              'model_ids': ['boats-model'],
            },
          },
        ];
      final events = EventBus();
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
      final accounts = services.accounts;
      final auth = services.auth;
      Future<void> inCharge(String id) async {
        final done = Completer<void>();
        final watch = app.listen(openWebUiCertifiedDatabaseServerProvider, (
          _,
          next,
        ) {
          if (next == id && !done.isCompleted) done.complete();
        }, fireImmediately: true);
        await done.future;
        watch.close();
      }

      Future<String> signIn(String name) async {
        await accounts.add(
          AddAccount(
            server: ServerDraft(name: 'Lab', url: owui.url),
            force: true,
          ),
        );
        await auth.loginWithPassword(
          PasswordLogin(username: '$name@example.com', password: 'pw-$name'),
        );
        final id = (await accounts.list()).activeAccountId!;
        await inCharge(id);
        return id;
      }

      final bo = switched ? await signIn('bo') : null;
      final ada = await signIn('ada');
      if (bo != null) {
        await accounts.switchTo(AccountRef(accountId: bo));
        await inCharge(bo);
        await accounts.switchTo(AccountRef(accountId: ada));
        await inCharge(ada);
      }
      await app
          .read(appDatabaseProvider)!
          .foldersDao
          .replaceServerFolders(owui.folders);
      final folders = app.listen(foldersProvider, (_, _) {});
      addTearDown(folders.close);
      await app.read(foldersProvider.future);
      final models = services.models;
      final settings = services.coreSettings;
      final picks = <String?>[];
      final account = app.listen(
        selectedModelProvider,
        (_, model) => picks.add(model?.id),
      );
      addTearDown(account.close);
      check((await models.list()).selectedId).equals('usual');
      for (final patch in const [
        AppSettingsPatch(newChatFolder: 'boats'),
        AppSettingsPatch(clear: ['newChatFolder']),
      ]) {
        check((await settings.set(patch)).newChatFolder)
            .equals(patch.newChatFolder);
        // Nothing has begun to look for the folder's model.
        check(app.read(pendingFolderIdProvider)).isNull();
        await pumpEventQueue();
        check((await models.list()).selectedId).equals('usual');
      }
      check(picks.toSet()).not((it) => it.contains('boats-model'));
    });
  }
}
