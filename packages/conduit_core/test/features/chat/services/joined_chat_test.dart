import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// How a chat here gets to be the one the server made of it.
enum _Road {
  /// The reply to its creation arrives, after a pull has stored the chat.
  lateReply,

  /// The reply is lost, and the next try finds the chat.
  secondTry,

  /// The reply is lost, and a pull finds the chat.
  pull,
}

void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning,
  );

  late AppDatabase db;
  late AppDatabase device;
  late FakeOpenWebUiServer server;
  late ChatSyncClient client;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = ChatSyncClient(server);
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await db.close();
    await device.close();
  });

  ChatApp start({required bool online, FakeOpenWebUiServer? answering}) {
    final app = ChatApp(
      db,
      device,
      client,
      online: online,
      answering: answering,
    );
    addTearDown(app.container.dispose);
    return app;
  }

  Future<List<String>> waiting() async => [
    for (final op in await db.select(db.outboxOps).get()) op.kind,
  ];

  Future<String> written(ChatApp app, List<String> questions) async {
    for (final question in questions) {
      await durableSend(app.container, question, null);
    }
    return app.container.read(activeConversationProvider)!.id;
  }

  Future<void> due() =>
      db.customStatement('UPDATE outbox_ops SET next_attempt_at = 0');

  Future<void> deleteQuestion(ChatApp app, String text) {
    final question = app.container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.content == text);
    return deleteChatMessageGroup(app.container, [question.id]);
  }

  Map<String, dynamic> historyOf(Map<String, dynamic> chat) =>
      (chat['chat'] as Map)['history'] as Map<String, dynamic>;

  /// The one chat on the server; a pinned one is not in its list.
  String made() => {
    for (final chat in server.getChatList()) chat['id'] as String,
    ...server.getPinnedChatIds(),
  }.single;

  /// The id chat [localId] has by now.
  Future<String> now(String localId) async =>
      await db.syncMetaDao.getChatRemapTarget(localId) ?? localId;

  /// Gives the first question of chat [localId] a second answer, not on the
  /// way to its end.
  Future<void> branch(String localId) async {
    final end = (await db.chatsDao.getChat(localId))!.currentMessageId!;
    final answer = (await db.messagesDao.getForChat(localId))
        .firstWhere((message) => message.role == 'assistant');
    await db.chatsDao.insertAnswerCopyWithOutbox(
      localId,
      answer.id,
      copyId: 'branch',
      text: 'Two herons.',
      updatedAt: 7000,
    );
    await db.chatsDao.patchChatCurrentMessageWithOutbox(
      localId,
      end,
      updatedAt: 7000,
    );
  }

  /// Another device rewrites the messages of chat [id] on the server, in the
  /// same second as everything else here: no date tells it apart.
  void elsewhere(
    String id,
    void Function(Map<String, dynamic> history, Map messages) change,
  ) {
    final history = historyOf(server.getChatById(id)!);
    change(history, history['messages'] as Map);
    server.saveFromTask(id, {'history': history});
  }

  void writeElsewhere(String id) {
    elsewhere(id, (history, messages) {
      final end = history['currentId'];
      history['currentId'] = 'storks';
      (messages[end] as Map)['childrenIds'] = ['storks'];
      messages['storks'] = {
        'id': 'storks',
        'parentId': end,
        'childrenIds': <String>[],
        'role': 'user',
        'content': 'And storks?',
        'timestamp': 7000,
      };
    });
  }

  void rewordElsewhere(String id) => elsewhere(id, (_, messages) {
    (messages.values.cast<Map>().firstWhere(
      (message) => message['content'] == 'Any herons?',
    ))['content'] = 'Any grey herons?';
  });

  const both = ['Any herons?', 'And egrets?'];

  // What happened since the creation was sent, here and on another device,
  // then what the chat says, the question it ends with and its title, which
  // both sides must agree on.
  final since =
      <
        ({
          String what,
          Future<void> Function(ChatApp app, String localId)? here,
          FutureOr<void> Function(String id)? there,
          List<String> says,
          String end,
          String? title,
        })
      >[
        (
          what: 'nothing',
          here: null,
          there: null,
          says: both,
          end: 'And egrets?',
          title: 'Any herons?',
        ),
        (
          what: 'a message written here',
          here: (app, _) => durableSend(app.container, 'And ibises?', null),
          there: null,
          says: [...both, 'And ibises?'],
          end: 'And ibises?',
          title: 'Any herons?',
        ),
        (
          what: 'a message deleted here',
          here: (app, _) => deleteQuestion(app, 'And egrets?'),
          there: null,
          says: ['Any herons?'],
          end: 'Any herons?',
          title: 'Any herons?',
        ),
        (
          what: 'words changed here',
          here: (app, localId) => app.container
              .read(chatLocksProvider)
              .runExclusive(localId, () async {
                final id = await now(localId);
                final answer = (await db.messagesDao.getForChat(id))
                    .firstWhere((message) => message.role == 'assistant');
                await db.chatsDao.saveAnswerTextWithOutbox(
                  id,
                  answer.id,
                  text: 'Three herons.',
                  updatedAt: 7000,
                );
              }),
          there: null,
          says: [...both, 'Three herons.'],
          end: 'And egrets?',
          title: 'Any herons?',
        ),
        (
          what: 'the other branch chosen here',
          here: (app, localId) => app.container
              .read(chatLocksProvider)
              .runExclusive(
                localId,
                () async => db.chatsDao.patchChatCurrentMessageWithOutbox(
                  await now(localId),
                  'branch',
                  updatedAt: 7000,
                ),
              ),
          there: null,
          says: [...both, 'Two herons.'],
          end: 'Any herons?',
          title: 'Any herons?',
        ),
        (
          what: 'a new name here',
          here: (app, localId) async => renameOpenWebUiConversation(
            app.container,
            await now(localId),
            'Waders',
          ),
          there: null,
          says: both,
          end: 'And egrets?',
          title: 'Waders',
        ),
        (
          what: 'a message written elsewhere',
          here: null,
          there: writeElsewhere,
          says: [...both, 'And storks?'],
          end: 'And storks?',
          title: 'Any herons?',
        ),
        (
          what: 'words changed elsewhere',
          here: null,
          there: rewordElsewhere,
          says: ['Any grey herons?', 'And egrets?'],
          end: 'And egrets?',
          title: 'Any herons?',
        ),
        (
          what: 'a message deleted elsewhere',
          here: null,
          there: (id) async {
            // A question still waiting for its answer here is kept.
            await (db.delete(db.outboxOps)..where(
                  (t) => t.kind.equals(OutboxKind.requestCompletion.name),
                ))
                .go();
            final messages = historyOf(server.getChatById(id)!)['messages'];
            server.deleteChatMessage(
              id,
              (messages as Map).values.cast<Map>().firstWhere(
                    (message) => message['content'] == 'And egrets?',
                  )['id']
                  as String,
            );
          },
          says: ['Any herons?'],
          end: 'Any herons?',
          title: 'Any herons?',
        ),
        (
          what: 'a new name and a pin elsewhere',
          here: null,
          there: (id) => server
            ..saveFromTask(id, {'title': 'Birds'})
            ..togglePin(id),
          says: both,
          end: 'And egrets?',
          title: 'Birds',
        ),
        (
          what: 'a message deleted here and one written elsewhere',
          here: (app, _) => deleteQuestion(app, 'And egrets?'),
          there: writeElsewhere,
          says: ['Any herons?', 'And storks?'],
          end: 'And storks?',
          title: 'Any herons?',
        ),
        (
          what: 'an earlier message deleted here and words changed elsewhere',
          here: (app, _) => deleteQuestion(app, 'Any herons?'),
          there: (id) => elsewhere(id, (_, messages) {
            for (final MapEntry(:key, :value) in messages.entries) {
              final Map message = value as Map;
              if (message['content'] == 'And egrets?') {
                message['content'] = 'And little egrets?';
              }
              // Open WebUI links a question once it is asked.
              if (messages[message['parentId']] case final Map parent) {
                parent['childrenIds'] = [key];
              }
            }
          }),
          says: ['And little egrets?'],
          end: 'And little egrets?',
          // The next question's once it is found again; a chat that has the
          // server's id by then keeps its name.
          title: null,
        ),
        (
          what: 'a new name here and words changed elsewhere',
          here: (app, localId) async => renameOpenWebUiConversation(
            app.container,
            await now(localId),
            'Waders',
          ),
          there: rewordElsewhere,
          says: ['Any grey herons?', 'And egrets?'],
          end: 'And egrets?',
          title: 'Waders',
        ),
        (
          what: 'a message written here and one elsewhere',
          here: (app, _) => durableSend(app.container, 'And ibises?', null),
          there: writeElsewhere,
          says: [...both, 'And ibises?', 'And storks?'],
          end: 'And ibises?',
          title: 'Any herons?',
        ),
      ];

  // The ways the chat here gets to be the one the server made.
  for (final road in _Road.values) {
    for (final (:what, :here, :there, :says, :end, :title) in since) {
      test('${road.name}, $what: one chat, the same on both sides', () async {
        final app = start(online: false);
        final localId = await written(app, both);
        if (says.contains('Two herons.')) await branch(localId);
        Future<void> happens() async {
          await there?.call(made());
        }

        app
          ..web.server = server
          ..goOnline();
        await due();
        switch (road) {
          case _Road.lateReply:
            client.holdReply = Completer<void>();
            final draining = app.engine.drainOutbox();
            await client.made.future;
            await happens();
            await app.pull();
            final changing = here?.call(app, localId);
            await pumpEventQueue();
            final reply = client.holdReply!;
            client.holdReply = null;
            reply.complete();
            await Future.wait([draining, ?changing]);
          case _Road.secondTry || _Road.pull:
            client.loseReply = true;
            await app.engine.drainOutbox();
            client.loseReply = false;
            await happens();
            await here?.call(app, localId);
            if (road == _Road.pull) await app.pull();
        }
        for (var i = 0; i < 3; i++) {
          await due();
          await app.engine.drainNow();
        }

        check(client.createChatCalls).equals(1);
        check(await waiting()).isEmpty();
        final id = made();
        check(await now(localId)).equals(id);
        final chat = (await db.select(db.chats).get()).single;
        check(chat.id).equals(id);

        final stored = server.getChatById(id)!;
        final messages = historyOf(stored)['messages'] as Map;
        final rows = await db.messagesDao.getForChat(id);
        check([
          for (final row in rows)
            if (row.content.isNotEmpty) row.content,
        ]).unorderedEquals(says);
        // Each message with its words and its place in the chat.
        check({
          for (final MapEntry(:key, :value) in messages.entries)
            key: [value['content'], value['parentId'], value['childrenIds']],
        }).deepEquals({
          for (final row in rows)
            row.id: [
              row.content,
              row.parentId,
              (jsonDecode(row.payload) as Map)['childrenIds'],
            ],
        });
        check(chat.title).equals(stored['title'] as String);
        if (title != null) check(chat.title).equals(title);
        check(chat.pinned).equals(stored['pinned'] as bool);
        final last = rows.firstWhere((row) => row.id == chat.currentMessageId);
        check([
          last.content,
          for (final row in rows)
            if (row.id == last.parentId) row.content,
        ]).contains(end);
        check(chat.currentMessageId)
            .equals(historyOf(stored)['currentId'] as String);
        check((chat.dirty, rows.any((row) => row.dirty)))
            .equals((false, false));
      });
    }
  }
}
