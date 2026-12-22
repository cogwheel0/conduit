import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  // Each way a list row is read: whole, a page at a time, by folder and
  // on its own.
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
}
