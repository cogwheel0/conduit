import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Mark All as Read reads the chats here before the server takes it, and what
/// else changes their read state meanwhile knows of it.
void main() {
  late AppDatabase db;
  ChatsDao dao() => db.chatsDao;
  Future<int?> readAt() async => (await dao().getChat('tide'))!.lastReadAt;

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

  test('a list asked for before the server took it puts no dot back', () async {
    final ahead = await dao().markAllReadAhead(await dao().allReadBoundary());
    final since = dao().localReadStateClock;
    await dao().applyListedLastReadAt('tide', 0, since: since);
    check(await readAt()).equals(100);

    await ahead.takeBack();
    ahead.end();
    check(await readAt()).equals(90);
    // Asked for from then on, a list says what is so.
    final now = dao().localReadStateClock;
    await dao().applyListedLastReadAt('tide', 95, since: now);
    check(await readAt()).equals(95);
  });

  test('a read since stays when it is refused, though it left the same '
      'date', () async {
    final ahead = await dao().markAllReadAhead(await dao().allReadBoundary());
    await dao().setLastReadAt('tide', 100);
    await ahead.takeBack();
    ahead.end();
    check(await readAt()).equals(100);
  });

  for (final (taken: taken, readSince: readSince, expected) in [
    (taken: false, readSince: false, 90),
    (taken: false, readSince: true, 100),
    (taken: true, readSince: false, 100),
  ]) {
    test('a mark of unread since that is refused leaves the chat as it was, '
        'the bulk read ${taken ? 'taken' : 'refused, too'}'
        '${readSince ? ', and read before the mark' : ''}', () async {
      final boundary = await dao().allReadBoundary();
      final ahead = await dao().markAllReadAhead(boundary);
      if (readSince) await dao().setLastReadAt('tide', 100);
      final previous = await dao().markUnread('tide');
      taken ? await dao().markAllRead(boundary) : await ahead.takeBack();
      ahead.end();
      check(await readAt()).equals(0);
      await dao().finishUnread('tide', refused: true, previous: previous);
      check(await readAt()).equals(expected);
    });
  }
}
