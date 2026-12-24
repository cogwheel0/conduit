import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kSettledHereMetadataKey;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// How a chat that is gone answers the update that carries a message.
enum _Gone { refuses, isNotFound, isGoneToARead, isGoneToTheFirstRead }

class _Client extends ChatSyncClient {
  _Client(super.server, this.how);

  final _Gone how;
  bool gone = false;

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    if (!gone) return super.updateChat(id, fullBlob);
    updateChatCalls++;
    if (how == _Gone.isNotFound) return null;
    throw const SyncTerminalException(statusCode: 401, message: 'refused');
  }

  /// As Open WebUI answers for a chat it does not have.
  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (!gone) return super.getChatRaw(id);
    if (how == _Gone.isNotFound) return null;
    if (how == _Gone.isGoneToARead || how == _Gone.isGoneToTheFirstRead) {
      updateChatCalls++;
    }
    final request = RequestOptions(path: '/api/v1/chats/$id');
    throw DioException(
      requestOptions: request,
      response: Response<dynamic>(
        requestOptions: request,
        statusCode: 401,
        data: {'detail': "We could not find what you're looking for :/"},
      ),
    );
  }
}

/// A message written here in a chat that another device deletes on the server.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final how in _Gone.values) {
    test('the chat stays with the message, which shows that it was not sent, '
        'and Retry asks the server once (${how.name})', () async {
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000)
        ..seedChat(
          id: 'heron',
          blob: {
            'title': 'Herons',
            'history': {
              'messages': <String, dynamic>{
                'q0': {
                  'id': 'q0',
                  'parentId': null,
                  'childrenIds': ['a0'],
                  'role': 'user',
                  'content': 'Any herons?',
                  'timestamp': 1,
                },
                'a0': {
                  'id': 'a0',
                  'parentId': 'q0',
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': 'Two.',
                  'done': true,
                  'timestamp': 1,
                },
              },
              'currentId': 'a0',
            },
          },
          createdAt: 1,
          updatedAt: 2,
        );
      final client = _Client(server, how);
      final db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(device.close);
      final app = ChatApp(db, device, client, online: true);
      addTearDown(app.container.dispose);
      final container = app.container;
      await app.pull();
      container
          .read(activeConversationProvider.notifier)
          .set(await container.read(loadConversationProvider('heron').future));

      // Open WebUI refuses a change of a chat it does not have.
      server.deleteChat('heron');
      client.gone = true;
      if (how == _Gone.isGoneToTheFirstRead) {
        // Joined after a lost reply, with no copy of the server's read since.
        await (db.update(db.chats)..where((t) => t.id.equals('heron'))).write(
          const ChatsCompanion(serverUpdatedAt: Value(null)),
        );
      }
      if (how == _Gone.isGoneToARead) {
        // An answer this device finished itself has the push read the chat first.
        final row = (await db.messagesDao.getMessage('heron', 'a0'))!;
        final payload = jsonDecode(row.payload) as Map<String, dynamic>;
        payload['metadata'] = {kSettledHereMetadataKey: true};
        await (db.update(db.messages)..where((t) => t.id.equals('a0'))).write(
          MessagesCompanion(payload: Value(jsonEncode(payload))),
        );
      }
      await durableSend(container, 'Any egrets?', null);
      await app.engine.drainNow();
      await app.engine.reconcileNow();

      Future<List<String>> own() async => [
        for (final row in await db.messagesDao.getForChat('heron'))
          if (row.role == 'user' && row.id != 'q0') row.content,
      ];
      Future<Map<String, String>> queue() async => {
        for (final op in await db.select(db.outboxOps).get())
          op.kind: op.status,
      };
      const refused = {
        'updateChat': OutboxStatus.failed,
        'requestCompletion': OutboxStatus.pending,
      };
      check(await own()).deepEquals(['Any egrets?']);
      check(await queue()).deepEquals(refused);

      final answer = (await db.messagesDao.getForChat('heron')).last.id;
      final shown = queuedCompletionInfoForMessageProvider(answer);
      container.listen(shown, (_, _) {});
      final info = (await container.read(shown.future))!;
      check(info.showsFailed).isTrue();

      final asked = client.updateChatCalls;
      await container.read(queuedCompletionActionsProvider).retry(info);
      await app.engine.drainNow();
      await app.engine.reconcileNow();

      check(client.updateChatCalls).equals(asked + 1);
      check(app.runner.asked).isEmpty();
      check(await own()).deepEquals(['Any egrets?']);
      check(await queue()).deepEquals(refused);
      check((await container.read(shown.future))!.showsFailed).isTrue();
    });
  }

  // As a message taken over from an old version's queue is stored, and one
  // sent in a chat that was only fetched to be shown.
  for (final update in [false, true]) {
    test('the words open though the chat\'s body was never stored, wait for no '
        'copy of the server\'s, and stay once '
        '${update ? 'cancelled' : 'asked about'}', () async {
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
      final client = _Client(server, _Gone.isNotFound)..gone = true;
      final db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(device.close);
      final app = ChatApp(db, device, client, online: true);
      addTearDown(app.container.dispose);
      await db.chatsDao.upsertEnvelopeStub(
        id: 'heron',
        title: 'Any egrets?',
        createdAt: 1,
        updatedAt: 1,
      );
      MessageRowData row(String id, String role, String? parentId) =>
          MessageRowData(
            id: id,
            chatId: 'heron',
            parentId: parentId,
            role: role,
            content: role == 'user' ? 'Any egrets?' : '',
            createdAt: 1,
            orderIndex: role == 'user' ? 0 : 1,
            payload: {
              'id': id,
              'parentId': parentId,
              'childrenIds': [if (role == 'user') 'a1'],
              'role': role,
              'content': role == 'user' ? 'Any egrets?' : '',
              'timestamp': 1,
            },
          );
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'heron',
        messages: [row('q1', 'user', null), row('a1', 'assistant', 'q1')],
        currentMessageId: 'a1',
        updatedAt: 1,
        enqueueUpdate: update,
        enqueueCompletion: true,
        completion: const RequestCompletionPayload(
          assistantMessageId: 'a1',
          model: 'model-1',
        ),
      );
      await (db.update(db.messages)..where((t) => t.id.equals('q1'))).write(
        const MessagesCompanion(dirty: Value(true)),
      );

      await app.engine.reconcileNow();
      final opening = loadConversationProvider('heron');
      app.container.listen(opening, (_, _) {}, onError: (_, _) {});
      final chat = await app.container.read(opening.future);
      check(chat.messages.map((m) => m.content)).contains('Any egrets?');
      app.container.read(activeConversationProvider.notifier).set(chat);

      await app.engine.drainNow();
      check(app.runner.asked).length.equals(update ? 0 : 1);
      final shown = queuedCompletionInfoForMessageProvider('a1');
      app.container.listen(shown, (_, _) {});
      final info = await app.container.read(shown.future);
      if (update) {
        check(info!.showsFailed).isTrue();
        await app.container.read(queuedCompletionActionsProvider).cancel(info);
      }
      await app.engine.reconcileNow();
      check((await db.messagesDao.getForChat('heron')).map((m) => m.content))
          .contains('Any egrets?');
    });
  }
}
