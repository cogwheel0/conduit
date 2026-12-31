import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Which chats show as read while the server has not answered a Mark All as Read.
void main() {
  late AppDatabase db;
  late ProviderContainer container;
  ChatsDao dao() => db.chatsDao;
  UnansweredAllReads all() =>
      container.read(unansweredAllReadsProvider.notifier);
  Future<bool> shownRead() async => all().reads(
    conversationFromListEntry((await dao().getChatMeta('tide'))!),
  );
  Future<void Function()> press({String accountId = 'home'}) async =>
      all().show(
        AllReadAsked(
          accountId: accountId,
          chats: dao(),
          boundary: await dao().allReadBoundary(),
        ),
      );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    container = ProviderContainer(
      overrides: [
        settledActiveAccountIdProvider.overrideWithBuild((_, _) => 'home'),
      ],
    );
    addTearDown(container.dispose);
    await dao().upsertEnvelopeStub(
      id: 'tide',
      title: 'Tides',
      createdAt: 1,
      updatedAt: 100,
      lastReadAt: 90,
    );
  });

  for (final (what, meanwhile, reads)
      in <(String, Future<void> Function(ChatsDao), bool)>[
        ('nothing', (_) async {}, true),
        ('news', (chats) => chats.touchActivity('tide', 120), false),
        ('a mark of unread', (chats) => chats.markUnread('tide'), false),
        ('a hold', (chats) => chats.holdUnread('tide'), false),
      ]) {
    test('$what since the press', () async {
      check(await shownRead()).isFalse();
      final end = await press();
      await meanwhile(dao());
      check(await shownRead()).equals(reads);
      end();
      check(await shownRead()).isFalse();
    });
  }

  test('a mark of unread that is still on its way as all are read gives way '
      'to them', () async {
    await dao().markUnread('tide');
    final end = await press();
    check(await shownRead()).isTrue();
    end();
  });

  test('of two presses, one that is refused leaves the other, and what is '
      "another account's counts for none here", () async {
    final others = await press(accountId: 'work');
    check(await shownRead()).isFalse();
    final first = await press();
    final second = await press();
    first();
    others();
    check(await shownRead()).isTrue();
    second();
    check(await shownRead()).isFalse();
  });
}
