import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// While the server hasn't taken a Mark All as Read, the chats show as read, and
/// nothing is stored.
void main() {
  late AppDatabase db;
  ChatsDao dao() => db.chatsDao;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await dao().upsertEnvelopeStub(
      id: 'tide',
      title: 'Tides',
      createdAt: 1,
      updatedAt: 100,
      lastReadAt: 90,
    );
  });

  Future<bool> dot() async {
    final chat = (await dao().watchChatList().first).single;
    return (chat.lastReadAt ?? 0) < chat.updatedAt;
  }

  Future<void Function()> press() async =>
      dao().showAllRead(await dao().allReadBoundary());

  test('the chats show as read at the press, with a list the server gave '
      'meanwhile, too, and as they were once it is refused', () async {
    final lists = <bool>[];
    final watched = dao()
        .watchChatList()
        .map((list) => list.single.lastReadAt! < list.single.updatedAt)
        .listen(lists.add);
    addTearDown(watched.cancel);
    check(await dot()).isTrue();
    await pumpEventQueue();
    final end = await press();
    await pumpEventQueue();
    check(lists.last).isFalse();
    check(await dot()).isFalse();
    check((await dao().getChat('tide'))!.lastReadAt).equals(90);
    await dao().applyListedLastReadAt(
      'tide',
      0,
      since: dao().localReadStateClock,
    );
    check(await dot()).isFalse();

    end();
    check(await dot()).isTrue();
    await pumpEventQueue();
    check(lists.last).isTrue();
  });

  for (final (what, meanwhile, unread) in [
    ('news', (ChatsDao dao) => dao.touchActivity('tide', 120), true),
    ('a mark of unread', (ChatsDao dao) => dao.markUnread('tide'), true),
    ('a hold', (ChatsDao dao) => dao.holdUnread('tide'), true),
    ('a read', (ChatsDao dao) => dao.setLastReadAt('tide', 100), false),
  ]) {
    test('$what since the press counts', () async {
      final end = await press();
      await meanwhile(dao());
      check(await dot()).equals(unread);
      end();
      check(await dot()).equals(unread);
    });
  }

  test('of two presses, one that is refused leaves the other', () async {
    final first = await press();
    final second = await press();
    first();
    check(await dot()).isFalse();
    second();
    check(await dot()).isTrue();
  });

  test('a chat held unread as it was pressed shows as read, too', () async {
    await dao().setLastReadAt('tide', 100);
    await dao().holdUnread('tide');
    check(await dot()).isTrue();
    final end = await press();
    check(await dot()).isFalse();
    end();
    check(await dot()).isTrue();
  });
}
