part of 'direct_send_history_links_test.dart';

final class _FailFinalPersistOnce {
  _FailFinalPersistOnce(this.finalContent);

  final String finalContent;
  var shouldFail = true;
  var failures = 0;
  var attempts = 0;
  bool deleteAfterResolution = false;
}

final class _FailFinalPersistOnceRepository extends ChatDatabaseRepository {
  _FailFinalPersistOnceRepository({
    required super.openWebUiDatabase,
    required super.directLocalDatabase,
    required this.control,
  });

  final _FailFinalPersistOnce control;

  @override
  Future<String?> resolveCurrentChatIdForMessage(
    ChatDatabaseLocation location, {
    required String recordedChatId,
    required String messageId,
    required String expectedRole,
  }) async {
    final id = await super.resolveCurrentChatIdForMessage(
      location,
      recordedChatId: recordedChatId,
      messageId: messageId,
      expectedRole: expectedRole,
    );
    if (id != null && control.deleteAfterResolution) {
      await location.database.customStatement(
        'DELETE FROM messages WHERE chat_id = ? AND id = ?',
        [id, messageId],
      );
    }
    return id;
  }

  @override
  Future<void> persistDirectMessages(
    ChatDatabaseLocation location, {
    required String chatId,
    required List<MessageRowData> messages,
    String? currentMessageId,
    int? updatedAt,
  }) async {
    final isTarget = messages.any(
      (message) =>
          message.role == 'assistant' &&
          message.content == control.finalContent,
    );
    if (isTarget) control.attempts++;
    if (isTarget && control.shouldFail) {
      control.shouldFail = false;
      control.failures++;
      throw StateError('injected failure before completion commit');
    }
    await super.persistDirectMessages(
      location,
      chatId: chatId,
      messages: messages,
      currentMessageId: currentMessageId,
      updatedAt: updatedAt,
    );
  }
}

void _retainedRetryTests() {
  for (final synced in [false, true]) {
    for (final scenario in [
      'second turn',
      'stored turn',
      'regeneration',
      'deletion before lock',
      'deletion after resolution',
    ]) {
      test('retained Direct retry after $scenario (synced: $synced)', () async {
        const answer = 'Amber tiles';
        final failure = _FailFinalPersistOnce(answer);
        final ProviderContainer container;
        final AppDatabase db;
        final _GatedAdapter adapter;
        final Conversation chat;
        if (synced) {
          final h = await _createRemappableDirectHarness(
            'tiles',
            failure: failure,
          );
          h.syncEngine.useA = false;
          (container, db, adapter, chat) = (
            h.container,
            h.db,
            h.adapter,
            h.chat,
          );
        } else {
          final h = await _createGatedDirectHarness(
            'tiles',
            repositoryBuilder: (db) => _FailFinalPersistOnceRepository(
              openWebUiDatabase: null,
              directLocalDatabase: db,
              control: failure,
            ),
          );
          (container, db, adapter, chat) = (
            h.container,
            h.db,
            h.adapter,
            h.chat,
          );
        }
        final id = chat.id;
        Future<void> respond(
          String question,
          String text, {
          bool regenerate = false,
        }) async {
          final started = adapter.nextRun();
          final send = regenerate
              ? regenerateMessage(container, question, null)
              : sendMessageWithContainer(container, question, null);
          final run = await started;
          run.add(DirectContentDelta(text));
          run.add(const DirectStreamDone());
          await run.close();
          await send;
        }

        await expectLater(respond('Which tiles?', answer), throwsStateError);
        expect(failure.failures, 1);
        final first = container.read(chatMessagesProvider).last.id;
        final original = (await db.messagesDao.getMessage(id, first))!;
        expect(original.content, isEmpty);
        String? child;
        var tip = first;
        var parent = original.parentId;
        switch (scenario) {
          case 'second turn':
            await respond('Which grout?', 'Ivory');
            final messages = container.read(chatMessagesProvider);
            child = messages[messages.length - 2].id;
            tip = messages.last.id;
          case 'stored turn':
            parent = null;
            child = 'remote-question';
            tip = 'remote-answer';
            await db.customStatement(
              'UPDATE messages SET parent_id = NULL, payload = ? '
              'WHERE chat_id = ? AND id = ?',
              [
                jsonEncode({
                  ...jsonDecode(original.payload) as Map,
                  'parentId': parent,
                  'childrenIds': [child],
                  'metadata': {'transport': 'direct'},
                }),
                id,
                first,
              ],
            );
            final rows = ChatBlobMapper.blobToRows(
              chatId: id,
              title: chat.title,
              createdAt: 1,
              updatedAt: 2,
              blob: {
                'history': {
                  'currentId': tip,
                  'messages': {
                    child: {
                      'id': child,
                      'parentId': first,
                      'childrenIds': [tip],
                      'role': 'user',
                      'content': 'How many?',
                    },
                    tip: {
                      'id': tip,
                      'parentId': child,
                      'childrenIds': [],
                      'role': 'assistant',
                      'content': 'Twelve',
                    },
                  },
                },
              },
            );
            await db.chatsDao.appendLocalOnlyMessages(
              chatId: id,
              messages: rows.messages,
              currentMessageId: tip,
            );
          case 'regeneration':
            await respond('Which tiles?', 'Blue tiles', regenerate: true);
          case 'deletion after resolution':
            failure.deleteAfterResolution = true;
        }
        container.read(activeConversationProvider.notifier).set(null);
        final attempts = failure.attempts;
        await db.customStatement('DELETE FROM outbox_ops');
        final pendingCreate = synced && scenario == 'second turn';
        if (pendingCreate) {
          await db.outboxDao.enqueue(
            kind: OutboxKind.createChat,
            chatId: id,
            contentHash: 'before-retry',
          );
        }
        final loaded = (await container
            .read(chatDatabaseRepositoryProvider)
            .loadConversation(
              id,
              preferred: synced
                  ? ChatStorageKind.openWebUi
                  : ChatStorageKind.directLocal,
            ))!;
        final locks = container.read(chatLocksProvider);
        // Queue the reopen behind a writer so the loaded snapshot can go stale.
        await locks.runExclusive(id, () async {
          container
              .read(activeConversationProvider.notifier)
              .set(loaded.withStorageMetadata);
          container
              .read(chatMessagesProvider.notifier)
              .setMessages(loaded.conversation.messages);
          await Future<void>.value();
          if (scenario == 'deletion before lock') {
            await db.customStatement(
              'DELETE FROM messages WHERE chat_id = ? AND id = ?',
              [id, first],
            );
          }
        });
        await locks.runExclusive(id, () async {});
        final row = await db.messagesDao.getMessage(id, first);
        final pending = await db.outboxDao.pendingForChat(id);
        if (child == null) {
          expect(failure.attempts, attempts);
          expect(pending, isEmpty);
          if (scenario != 'regeneration') {
            expect(row, isNull);
          } else {
            expect(row!.content, 'Blue tiles');
          }
          return;
        }
        expect(failure.attempts, attempts + 1);
        final current = (await db.chatsDao.getChat(id))!;
        expect(current.currentMessageId, tip);
        expect(row!.content, answer);
        expect(row.orderIndex, original.orderIndex);
        expect(row.parentId, parent);
        final payload = jsonDecode(row.payload);
        expect(payload['childrenIds'], [child]);
        expect(payload['parentId'], parent);
        final metadata = payload['metadata'] as Map;
        if (scenario == 'stored turn') {
          expect(metadata.containsKey('childrenIds'), isFalse);
          expect(metadata.containsKey('parentId'), isFalse);
        } else {
          expect(metadata['childrenIds'], [child]);
          expect(metadata['parentId'], original.parentId);
        }
        expect((await db.messagesDao.getMessage(id, tip))!.parentId, child);
        if (synced) {
          if (pendingCreate) {
            expect(pending.single.kind, 'createChat');
            expect(pending.single.contentHash, isNot('before-retry'));
          } else {
            expect(pending.single.kind, 'updateChat');
            expect(jsonDecode(pending.single.payload), {'v': 2});
          }
          final blob = ChatBlobMapper.rowsToBlob(
            chatRowsFromDb(current, await db.messagesDao.getForChat(id)),
          );
          expect(blob['history']['currentId'], tip);
        } else {
          expect(pending, isEmpty);
        }
      });
    }
  }
}
