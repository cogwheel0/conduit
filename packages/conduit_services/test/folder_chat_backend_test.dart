@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/every_backend.dart';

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
      for (final says in ['none', 'one', 'one a second too late']) {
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
              'model_ids': ['model-openWebUi'],
            };
            owui.folders = [
              {'id': 'boats', 'name': 'Boats', 'data': const {}},
            ];
            if (says == 'one') owui.folderNow = (it) => {...it, 'data': own};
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
              final folder = await all.services.folderSettings.draftModel(
                'boats',
              );
              if (says == 'one a second too late') {
                owui.folderNow = (it) => {...it, 'data': own};
              }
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
              await all.press(text);
            }
            // A send can return while another drain of the outbox has its request.
            await syncAtRest(all.runtime);
            final reached = {
              for (final MapEntry(:key, :value) in all.received.entries)
                if (value.any((it) => it.contains(text))) key,
            };
            check(reached)
                .deepEquals({isDefault ? last : Backend.openWebUi});
          });
        }
      }
    }
  }

  test('Mac: a model of the account picked last is the one a folder without a model '
      'starts on', () async {
    final all = await EveryBackend.start(mac: true);
    all.owuis[Backend.openWebUi]!.folders = [
      {'id': 'boats', 'name': 'Boats', 'data': const {}},
    ];
    await all.app
        .read(appDatabaseProvider)!
        .foldersDao
        .replaceServerFolders(all.owuis[Backend.openWebUi]!.folders);
    all.app.listen(foldersProvider, (_, _) {});
    await all.app.read(foldersProvider.future);
    await all.services.models.select('shared-model');
    check(
      (await all.services.folderSettings.draftModel('boats')).modelIds,
    ).deepEquals(['shared-model']);
  });
}
