import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/shared_chat.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/missing_chat_bodies.dart';
import 'package:conduit_core/sync/others_chats.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullSync;
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/chat_app.dart';

const _theirs = 'chat-of-wren';
const _mine = 'chat-of-mine';

/// Another person's chat is never the account's to store: its rows would be
/// pushed as this account's, and say nothing of what it may do there.
void main() {
  late AppDatabase db;
  late AppDatabase device;
  late FakeOpenWebUiServer server;
  late ChatApp app;
  late ChatSyncClient client;

  void open({bool knowsUser = true}) => app = ChatApp(
    db,
    device,
    client = ChatSyncClient(server),
    online: true,
    knowsUser: knowsUser,
  );

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 9000);
    for (final (id, owner) in [
      (_theirs, 'wren'),
      (_mine, null),
    ]) {
      server.seedChat(
        id: id,
        createdAt: 1,
        updatedAt: 1,
        ownerId: owner,
        takesReplies: owner == 'wren',
        blob: {
          'title': 'Herons',
          'history': {
            'currentId': 'q-$id',
            'messages': {
              'q-$id': {
                'id': 'q-$id',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'Any herons?',
                'timestamp': 1,
              },
            },
          },
        },
      );
    }
  });
  tearDown(() async {
    await pumpEventQueue();
    app.container.dispose();
    await db.close();
    await device.close();
  });

  Future<bool> stored(String id) async => await db.chatsDao.getChat(id) != null;

  for (final knowsUser in [true, false]) {
    test('one read again while it is open is handed on, and not stored'
        '${knowsUser ? '' : ', though it isn\'t known yet who is signed in'}', () async {
      open(knowsUser: knowsUser);
      for (var read = 0; read < 2; read++) {
        final chat = await app.engine.pullChatNow(_theirs);
        check(chat).isNotNull().has((it) => it.messages.length, 'length').equals(1);
      }
      check(await stored(_theirs)).isFalse();
      await app.engine.pullChatNow(_mine);
      check(await stored(_mine)).equals(knowsUser);
    });
  }

  test('one listed without its owner keeps no body, whoever reads it', () async {
    open();
    for (final read in [
      () => app.engine.requestPull(reason: 'test'),
      () => readMissingChatBodies(
        client: client,
        pull: PullSync(
          client: client,
          db: db,
          locks: ConversationLocks(),
          readerAccountId: () => FakeOpenWebUiServer.userId,
        ),
        db: db,
        goOn: () => true,
        unread: UnreadBodies(),
      ),
    ]) {
      await db.chatsDao.upsertEnvelopeStub(
        id: _theirs,
        title: 'Herons',
        createdAt: 1,
        updatedAt: 1,
        archived: false,
      );
      await db.chatsDao.holdUnreadUntilPulled(_theirs, 1);
      await read();
      check(await stored(_theirs)).isFalse();
      check(await db.messagesDao.getForChat(_theirs)).isEmpty();
    }
  });

  group('one stored as the account\'s own', () {
    /// As versions before stored it, and with something to send.
    setUp(() async {
      open();
      final before = PullSync(
        client: ChatSyncClient(server),
        db: db,
        locks: ConversationLocks(),
      );
      await before.pullChat(_theirs);
      await before.pullChat(_mine);
      await (db.update(db.chats)..where((t) => t.id.equals(_theirs))).write(
        const ChatsCompanion(dirty: Value(true)),
      );
      await db.outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: _theirs,
      );
      check(await stored(_theirs)).isTrue();
    });

    Future<void> healed() async {
      check(await stored(_theirs)).isFalse();
      check(await stored(_mine)).isTrue();
      check(await db.select(db.outboxOps).get()).isEmpty();
      check(server.getChatById(_theirs)).isNotNull();
      check((client.updateChatCalls, client.deleteChatCalls)).equals((0, 0));
    }

    test('goes as it is opened, which reads it from its server', () async {
      final chat = await app.container.read(
        loadConversationProvider(_theirs).future,
      );
      check(chat.metadata[kChatWriteAccessMetadataKey]).equals(true);
      await healed();
    });

    test('stays with a message that only this device has', () async {
      await (db.update(db.messages)..where((t) => t.chatId.equals(_theirs)))
          .write(const MessagesCompanion(dirty: Value(true)));
      // A server takes no save of it from another account; this one would.
      await db.outboxDao.purgeChat(_theirs);
      await app.engine.pullChatNow(_theirs);
      await app.engine.requestPull(reason: 'test');
      await app.container.read(loadConversationProvider(_theirs).future);
      final (:payload, :dirty) = switch (await db.messagesDao.getForChat(
        _theirs,
      )) {
        [final message] => (payload: message.payload, dirty: message.dirty),
        final other => fail('$other'),
      };
      check(payload).contains('Any herons?');
      check(dirty).isTrue();
      check(await stored(_theirs)).isTrue();
      check(client.deleteChatCalls).equals(0);
    });

    for (final kind in [
      OutboxKind.updateChat,
      OutboxKind.deleteChat,
      OutboxKind.deleteMessages,
      OutboxKind.requestCompletion,
    ]) {
      test('sends nothing while it stays: ${kind.name}', () async {
        await (db.update(db.messages)..where((t) => t.chatId.equals(_theirs)))
            .write(const MessagesCompanion(dirty: Value(true)));
        await db.outboxDao.purgeChat(_theirs);
        final before = jsonEncode(server.getChatById(_theirs));
        await db.outboxDao.enqueue(
          kind: kind,
          chatId: _theirs,
          payload: switch (kind) {
            OutboxKind.deleteMessages => {
              kDeleteMessagesIdsKey: ['q-$_theirs'],
            },
            OutboxKind.requestCompletion => const RequestCompletionPayload(
              assistantMessageId: 'a-theirs',
              model: 'model-1',
            ).toJson(),
            _ => const {},
          },
        );
        await app.engine.drainNow();
        check(jsonEncode(server.getChatById(_theirs))).equals(before);
        check(app.runner.asked).isEmpty();
        check(
          (await db.select(db.outboxOps).get()).single.status,
        ).equals('failed');
        check(await db.messagesDao.getForChat(_theirs)).length.equals(1);
      });
    }

    test('is none begun here', () async {
      final rows = ChatBlobMapper.blobToRows(
        chatId: 'local:new',
        blob: const {'title': 'Egrets'},
        title: 'Egrets',
        createdAt: 1,
        updatedAt: 1,
      );
      await db.chatsDao.insertLocalChatWithCreateOp(
        chat: rows.chat,
        messages: rows.messages,
        blobRows: rows,
        contentHash: 'egrets',
      );
      check(
        await db.chatsDao.idsOwnedByOthers(FakeOpenWebUiServer.userId),
      ).deepEquals([_theirs]);
      await db.dropOthers(ConversationLocks(), FakeOpenWebUiServer.userId);
      check(await stored('local:new')).isTrue();
      check(await db.outboxDao.pendingForChat('local:new')).isNotEmpty();
    });

    test('is not one of the account that just left, at any moment of a load', () async {
      const other = User(
        id: 'wren',
        username: 'wren',
        email: 'wren@example.test',
        role: 'user',
      );
      for (var step = 0; step < 60; step++) {
        app.switchTo(FakeOpenWebUiServer.user);
        app.container.invalidate(loadConversationProvider(_mine));
        final opening = app.container
            .read(loadConversationProvider(_mine).future)
            .then<Object?>((chat) => chat, onError: (Object error) => error);
        for (var turn = 0; turn < step; turn++) {
          await Future<void>.value();
        }
        app.switchTo(other);
        await opening;
        check(because: 'after $step turns', await stored(_mine)).isTrue();
      }
    });

    test('goes at the next sync, and stays on the page if it is open', () async {
      final read = server.getChatById(_theirs)!;
      app.container
          .read(activeConversationProvider.notifier)
          .set(parseFullConversationModel(read));
      await app.engine.requestPull(reason: 'test');
      await healed();
      await pumpEventQueue();
      check(app.container.read(activeConversationProvider)?.id).equals(_theirs);
    });

    test('goes as it is read again', () async {
      check(await app.engine.pullChatNow(_theirs)).isNotNull();
      await healed();
    });

    test('is not sent, and goes as that is up', () async {
      await app.engine.drainNow();
      await healed();
    });
  });
}
