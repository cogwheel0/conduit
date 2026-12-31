/// What a sign-out deletes for good, and that the question before it knows.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart'
    show KeptOnlyHere;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/two_kinds_device.dart';

const _nothing = (chats: false, notes: false);

void main() {
  late TwoKindsDevice device;
  late TwoKindsProcess process;
  late String libreChat;
  late ProviderContainer app;

  KeptOnlyHereReader asked() => app.read(keptOnlyHereProvider.notifier);
  AppDatabase openWebUi() => app.read(appDatabaseProvider)!;

  Future<void> chat(AppDatabase database, String id) =>
      database.chatsDao.upsertLocalOnlyChat(
        rows: ChatBlobMapper.blobToRows(
          blob: {
            'title': 'Kettle',
            'history': {'currentId': null, 'messages': <String, dynamic>{}},
          },
          chatId: id,
          title: 'Kettle',
          createdAt: 1,
          updatedAt: 1,
        ),
      );
  Future<void> note(String id) => openWebUi()
      .into(openWebUi().notes)
      .insert(
        NotesCompanion.insert(
          id: id,
          title: 'Tea',
          createdAt: 1,
          updatedAt: 1,
        ),
      );

  setUp(() async {
    device = await TwoKindsDevice.open();
    addTearDown(device.close);
    process = await device.start(save: ['owui']);
    app = process.container;
    libreChat = (await device.addLibreChat(process)).id;
    await process.opened();
  });

  test('chats and notes that their server has are nothing to lose', () async {
    await chat(openWebUi(), 'from-the-server');
    await note('from-the-server');
    check(await asked().read()).equals(_nothing);
    check(await asked().ofAccount('owui')).equals(_nothing);
  });

  for (final parked in [false, true]) {
    test('what Open WebUI never got is told, of its account '
        '${parked ? 'while another is in use' : 'in use'}, too', () async {
      await chat(openWebUi(), 'local:kettle');
      if (parked) await process.switcher.useLibreChat(libreChat);
      check(await asked().read()).equals((chats: true, notes: false));
      check(await asked().ofAccount('owui'))
          .equals((chats: true, notes: false));
      check(await asked().ofAccount('another')).equals(_nothing);

      if (parked) await process.switcher.useOpenWebUi('owui');
      await note('local:tea');
      if (parked) await process.switcher.useLibreChat(libreChat);
      check(await asked().ofAccount('owui')).equals((chats: true, notes: true));
    });
  }

  test('notes alone are told without chats', () async {
    await note('local:tea');
    check(await asked().read()).equals((chats: false, notes: true));
    check(await asked().ofAccount('owui')).equals((chats: false, notes: true));
  });

  for (final keep in [true, false]) {
    test('chats of the device go with everything'
        '${keep ? ', the server kept, too' : ''}, and with no one '
        'account', () async {
      await chat(app.read(directLocalDatabaseProvider), 'kettle');
      check(await asked().ofAccount('owui')).equals(_nothing);
      check(await asked().read()).equals((chats: true, notes: false));
      check(app.read(keptOnlyHereProvider)).equals((chats: true, notes: false));

      await app.read(signOutCoordinatorProvider).signOut(keepServerDetails: keep);

      check(await app.read(deviceChatsExistProvider)()).isFalse();
      check(await asked().read()).equals(_nothing);
    });
  }

  test('the earlier messages of a copied Hermes chat are only here', () async {
    await app
        .read(hermesCopiedHistoryStoreProvider)
        .save(
          connectionIdentity: 'https://hermes.example.com',
          sessionId: 'copy',
          messages: [
            {'role': 'user', 'content': 'Is the kettle on?'},
          ],
        );
    check(await asked().read()).equals((chats: true, notes: false));
  });

  test('not known is said as if there were some', () async {
    final unread = ProviderContainer(
      overrides: [
        deviceChatsExistProvider.overrideWithValue(
          () => throw StateError('the disk is gone'),
        ),
      ],
    );
    addTearDown(unread.dispose);
    check(await unread.read(keptOnlyHereProvider.notifier).read())
        .equals((chats: true, notes: true));
  });

  test('an answer that takes too long is not known', () {
    const limit = Duration(seconds: 7);
    fakeAsync((async) {
      final slow = ProviderContainer(
        overrides: [
          deviceChatsExistProvider.overrideWithValue(
            () => Completer<bool>().future,
          ),
          keptOnlyHereLimitProvider.overrideWithValue(limit),
        ],
      );
      KeptOnlyHere? answer;
      unawaited(
        slow.read(keptOnlyHereProvider.notifier).read().then((it) => answer = it),
      );
      async.elapse(limit - const Duration(milliseconds: 1));
      check(answer).isNull();
      async.elapse(const Duration(milliseconds: 1));
      check(answer).equals((chats: true, notes: true));
      slow.dispose();
    });
  });
}
