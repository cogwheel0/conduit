import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/chat_merger.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('sets and clears the share link every list read carries', () async {
    await db.chatsDao.upsertEnvelopeStub(
      id: 'env-share',
      title: 'Kite festival',
      createdAt: 10,
      updatedAt: 20,
      folderId: const Value('f-1'),
    );
    Future<List<String?>> read() async => [
      (await db.chatsDao.watchChatList().first).single.shareId,
      (await db.chatsDao.watchChatList(regularLimit: 1).first).single.shareId,
      (await db.chatsDao.getChatsInFolder('f-1')).single.shareId,
      (await db.chatsDao.getChatMeta('env-share'))!.shareId,
    ];

    await db.chatsDao.updateEnvelope(
      'env-share',
      shareId: const Value('share-kite'),
    );
    check(await read()).deepEquals(List.filled(4, 'share-kite'));
    await db.chatsDao.updateEnvelope(
      'env-share',
      title: const Value('Kite day'),
    );
    check(await read()).deepEquals(List.filled(4, 'share-kite'));
    await db.chatsDao.updateEnvelope('env-share', shareId: const Value(null));
    check(await read()).deepEquals(List.filled(4, null));
    check((await db.chatsDao.getChat('env-share'))!.updatedAt).equals(20);
  });

  group('the link of a copy the server sent', () {
    int read() => db.chatsDao.beginServerRead();
    Future<void> changeHere(String? link) =>
        db.chatsDao.updateEnvelope('chat-kite', shareId: Value(link));
    Future<String?> stored() async =>
        (await db.chatsDao.getChat('chat-kite'))!.shareId;

    /// Stores a copy read at [readAt], dated [at], with [link] in it.
    Future<ChatMergeWriteResult> store(
      String? link, {
      int? readAt,
      int at = 100,
    }) => db.chatsDao.mergeServerChat(
      server: ChatRows(
        chat: ChatRowData(
          id: 'chat-kite',
          title: 'Kite festival',
          createdAt: 100,
          updatedAt: at,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
      readAt: readAt,
      shareId: link,
    );

    for (final (label, before, after, elsewhere) in [
      ('made', null, 'share-kite', null),
      ('deleted', 'share-kite', null, 'share-elsewhere'),
    ]) {
      for (final known in [true, false]) {
        test('read before one was $label here does not replace it, the chat '
            '${known ? 'stored' : 'not stored'} before', () async {
          if (known) await store(before, readAt: read());
          final older = read();
          await changeHere(after);

          await store(before, readAt: older, at: 200);

          check(await stored()).equals(after);
          check((await db.chatsDao.getChat('chat-kite'))!.serverUpdatedAt)
              .equals(200);
        });
      }

      test('read since one was $label here is taken, and stays as an older '
          'read lands', () async {
        await store(before, readAt: read());
        final older = read();
        await changeHere(after);

        await store(elsewhere, readAt: read());
        check(await stored()).equals(elsewhere);
        await store('share-first', readAt: older);

        check(await stored()).equals(elsewhere);
      });
    }

    test('is not the latest known when the merge refuses the copy', () async {
      await store(null, readAt: read());
      await changeHere('share-kite');
      await store('share-elsewhere', readAt: read(), at: 200);
      final held = read();

      final refused = await store('share-kite', readAt: read());
      check(refused.staleRead).isTrue();
      await store('share-elsewhere', readAt: held, at: 200);

      check(await stored()).equals('share-elsewhere');
    });

    test('is the last one stored for a chat never changed here', () async {
      await store(null, readAt: read());
      final older = read();
      await store('share-second', readAt: read());

      await store('share-first', readAt: older);

      check(await stored()).equals('share-first');
    });

    test('does not replace one changed here when the copy does not say when '
        'it was read', () async {
      await store(null, readAt: read());
      await changeHere('share-kite');

      await store(null);

      check(await stored()).equals('share-kite');
    });

    group('once every link of the account was deleted', () {
      late int beforeDeletion;
      setUp(() async {
        await store(null, readAt: read());
        await changeHere('share-kite');
        beforeDeletion = read();
        await db.chatsDao.clearServerWideShareLinks('account-kite');
      });

      test('is not brought back by a copy read before', () async {
        await store('share-kite', readAt: beforeDeletion);

        check(await stored()).isNull();
      });

      test('is one made elsewhere since, and stays as an older read '
          'lands', () async {
        final older = read();
        await store('share-elsewhere', readAt: read());

        await store(null, readAt: older);

        check(await stored()).equals('share-elsewhere');
      });
    });
  });
}
