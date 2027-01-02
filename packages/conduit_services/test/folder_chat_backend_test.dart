@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/every_backend.dart';
import 'support/fake_owui_auth_server.dart';

/// Where the first message of a new chat in an account's folder goes, as each server
/// sees it: never to another service for that one was picked last in some other chat.
void main() {
  for (final mac in [true, false]) {
    for (final last in [
      Backend.hermes,
      Backend.pier,
      Backend.apple,
      Backend.libreChat,
    ]) {
      for (final says in [
        'none',
        'one',
        'one a second too late',
        'one after a while',
      ]) {
        for (final isDefault in [false, true]) {
          if (isDefault && (last == Backend.libreChat || says != 'none')) {
            continue;
          }
          test('${mac ? 'Mac' : 'phone'}: ${last.name} picked last'
              '${isDefault ? ' and the Default Model' : ''}, the folder says '
              '$says', () async {
            final all = await EveryBackend.start(mac: mac);
            final owui = all.owuis[Backend.openWebUi]!;
            final app = all.app;
            const own = {
              'model_ids': ['shared-model'],
            };
            // As the server lists them: only the folder itself says its model.
            owui
              ..folders = [
                {'id': 'boats', 'name': 'Boats'},
              ]
              ..folderNow = (it) => {...it, 'data': const {}};
            final late = says == 'one after a while' ? Completer<void>() : null;
            owui.holdFolder = late;
            if (says == 'one' || late != null) {
              owui.folderNow = (it) => {...it, 'data': own};
            } else if (says != 'none') {
              // It gets its model right after it was asked.
              owui.folderNow = (it) {
                owui.folderNow = (it) => {...it, 'data': own};
                return {...it, 'data': const {}};
              };
            }
            await app
                .read(appDatabaseProvider)!
                .foldersDao
                .replaceServerFolders(owui.folders);
            app.listen(foldersProvider, (_, _) {});
            await app.read(foldersProvider.future);

            final other = WalkChat(last, 1);
            await all.begin(other);
            await all.press('${other.mark} q0');
            await all.answered();
            other.last = all.shown;
            final id = all.models[last]!;
            if (isDefault) {
              await app.read(appSettingsProvider.notifier).setDefaultModel(id);
            }
            await all.switchTo(Backend.openWebUi);
            if (mac) {
              startNewChat(app);
              if (last != Backend.libreChat) {
                await all.services.models.select(id);
              }
            }

            const text = 'mark-folder-1 first';
            if (mac) {
              // As the window does it (`ComposerStore::new_chats_model`).
              final asked = all.services.folderSettings.draftModel('boats');
              await pumpEventQueue();
              late?.complete();
              final folder = await asked;
              final model =
                  folder.modelIds.firstOrNull ??
                  (await all.services.models.list()).selectedId;
              await all.turns.send(
                SendTurn(text: text, folderId: 'boats', model: model, picked: ''),
              );
            } else {
              startNewChat(app);
              app.read(pendingFolderIdProvider.notifier).set('boats');
              unawaited(restoreFolderDraftModel(app, 'boats'));
              final sending = all.press(text);
              await pumpEventQueue();
              late?.complete();
              await sending;
            }
            // A send can return while another drain of the outbox has its request.
            await syncAtRest(all.runtime);
            final reached = {
              for (final MapEntry(:key, :value) in all.received.entries)
                if (value.any((it) => it.contains(text))) key,
            };
            check(reached)
                .deepEquals({isDefault ? last : Backend.openWebUi});
            if (isDefault) return;
            // The folder's own where it said so in time, else the account's first.
            check(owui.chats.completions.last['model']).equals(
              says == 'one' || late != null ? 'shared-model' : 'model-openWebUi',
            );
          });
        }
      }
    }
  }

  group('Mac: where the folder has no model, it starts on', () {
    late EveryBackend all;
    late FakeOwuiAuthServer owui;

    Future<void> start({
      List<String> serversDefault = const [],
      bool keepsDirect = false,
    }) async {
      all = await EveryBackend.start(
        mac: true,
        before: (owuis) {
          final it = owuis[Backend.openWebUi]!..defaultModels = serversDefault;
          if (!keepsDirect) return;
          it
            ..permissions = {
              'features': {'direct_tool_servers': true},
            }
            ..keepDirectConnection('ada@example.com', model: 'kept-model');
        },
      );
      owui = all.owuis[Backend.openWebUi]!;
      owui.folders = [
        {'id': 'boats', 'name': 'Boats', 'data': const {}},
      ];
      await all.app
          .read(appDatabaseProvider)!
          .foldersDao
          .replaceServerFolders(owui.folders);
      all.app.listen(foldersProvider, (_, _) {});
      await all.app.read(foldersProvider.future);
    }

    Future<FolderDraftModel> says() =>
        all.services.folderSettings.draftModel('boats');

    test('the model of the account picked last, and says that it is no folder\'s '
        'own', () async {
      await start();
      await all.services.models.select('shared-model');
      final it = await says();
      check(it.modelIds).deepEquals(['shared-model']);
      check(it.fromAccount).isTrue();
      owui.folderNow = (it) => {
        ...it,
        'data': {
          'model_ids': ['model-openWebUi'],
        },
      };
      final own = await says();
      check(own.modelIds).deepEquals(['model-openWebUi']);
      check(own.fromAccount).isFalse();
    });

    test('none while the account\'s can\'t be read, and a Direct connection kept in the '
        'account, picked last, is told as another service', () async {
      await start(keepsDirect: true);
      final app = all.app;
      final models = all.services.models;
      bool isKept(Model it) =>
          directBindingOf(it)?.source == DirectModelSource.openWebUi;
      final listed = Completer<Model>();
      final watch = app.listen(modelsProvider, (_, now) {
        final it = now.value?.where(isKept).firstOrNull;
        if (it != null && !listed.isCompleted) listed.complete(it);
      }, fireImmediately: true);
      final kept = await listed.future;
      watch.close();
      final list = await models.select(kept.id);
      check([
        for (final it in list.models)
          if (!it.otherService) it.id,
      ]).unorderedEquals(['model-openWebUi', 'shared-model']);
      check((await says()).modelIds).deepEquals(['model-openWebUi']);

      owui.modelsBroken = true;
      await app.read(optimizedStorageServiceProvider).saveLocalModels(const []);
      app.invalidate(modelsProvider);
      final it = await says();
      check(it.modelIds).isEmpty();
      check(it.fromAccount).isTrue();
      // The window leaves the one selected alone for that.
      final now = await models.list();
      check(now.selectedId).equals(kept.id);
      check(now.models.singleWhere((it) => it.id == kept.id).otherService)
          .isTrue();
    });

    for (final known in [true, false]) {
      test('the default that the server names, not the first model listed, where '
          'another service\'s was picked last: ${known ? 'known already' : 'asked for it'}', () async {
        await start(serversDefault: ['shared-model']);
        final app = all.app;
        final heard = Completer<void>();
        final watch = app.listen(defaultModelProvider, (_, _) {
          if (knownDefaultModel(app.read) != null && !heard.isCompleted) {
            heard.complete();
          }
        }, fireImmediately: true);
        await heard.future;
        watch.close();
        // What the server said without a Default Model says nothing under one, here
        // one that is gone. It is asked for that in the background, too, and answers
        // no one yet.
        final held = known ? null : Completer<void>();
        owui.holdConfig = held;
        if (!known) {
          await app
              .read(appSettingsProvider.notifier)
              .setDefaultModel('model-gone');
        }
        await all.services.models.select(all.models[Backend.hermes]!);
        final said = says();
        await pumpEventQueue();
        check(knownDefaultModel(app.read)?.id)
            .equals(known ? 'shared-model' : null);
        held?.complete();
        check((await said).modelIds).deepEquals(['shared-model']);
      });
    }

    for (final kept in [true, false]) {
      test('${kept ? 'a model of the list kept on this device' : 'none'}, where the '
          'account\'s can\'t be read and another service\'s was picked '
          'last', () async {
        await start();
        await all.services.models.select(all.models[Backend.hermes]!);
        owui.modelsBroken = true;
        final app = all.app;
        if (!kept) {
          await app
              .read(optimizedStorageServiceProvider)
              .saveLocalModels(const []);
        }
        app.invalidate(modelsProvider);
        final it = await says();
        check(it.modelIds).length.equals(kept ? 1 : 0);
        // Either way it is asked for again as the models change.
        check(it.fromAccount).isTrue();
        for (final id in it.modelIds) {
          check(id).startsWith('model-');
        }
      });
    }
  });
}
