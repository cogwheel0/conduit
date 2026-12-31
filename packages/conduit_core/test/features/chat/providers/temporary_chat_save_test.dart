import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/temporary_chat_save.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

ChatMessage _message(String role, String content) => ChatMessage(
  id: '$role-${content.length}',
  role: role,
  content: content,
  timestamp: DateTime(2026),
);

void main() {
  group('temporaryChatTitle', () {
    test('uses the first user message', () {
      check(
        temporaryChatTitle([
          _message('assistant', 'Hello there'),
          _message('user', 'Plan my week'),
        ]),
      ).equals('Plan my week');
    });

    test('cuts long messages at 50 characters', () {
      final long = 'x' * 60;
      check(temporaryChatTitle([_message('user', long)]))
          .equals('${'x' * 50}...');
      // What is drawn, with the name of a picked model.
      check(temporaryChatTitle([_message('user', '<@M:tide|Tide> $long')]))
          .equals('@Tide ${'x' * 44}...');
    });

    test('falls back to the first message, then New Chat', () {
      check(temporaryChatTitle([_message('assistant', 'Only reply')]))
          .equals('Only reply');
      check(temporaryChatTitle([_message('user', '')])).equals('New Chat');
      check(temporaryChatTitle(const [])).equals('New Chat');
    });
  });

  group('saveTemporaryChat', () {
    final transcript = [
      _message('user', 'Plan my week'),
      _message('assistant', 'Sure'),
    ];

    Conversation temporary(
      String id, {
      String? folderId,
      List<ChatMessage>? messages,
      Map<String, dynamic> chatParams = const {},
    }) => Conversation(
      id: id,
      title: 'Temporary',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      messages: messages ?? transcript,
      folderId: folderId,
      chatParams: chatParams,
    );

    late _CreatingApi api;

    ProviderContainer container({
      String id = 'local:temp-1',
      String? folderId,
      bool empty = false,
      _CreatingApi? withApi,
      ApiService? realApi,
      List<ChatMessage>? messages,
      Map<String, dynamic> chatParams = const {},
      bool listed = true,
      Map<String, dynamic>? permissions,
      SyncApiClient? sync,
      DatabaseManager? databases,
      Override? store,
    }) {
      api = withApi ?? _CreatingApi();
      final container = ProviderContainer(
        overrides: [
          if (store == null)
            ...openWebUiStorageOpenOverrides(
              database: databases?.openForServerId('save-test'),
            )
          else
            store,
          if (databases != null)
            databaseManagerProvider.overrideWithValue(databases),
          databaseOpenerProvider.overrideWithValue(_MemoryDatabaseOpener()),
          apiServiceProvider.overrideWithValue(realApi ?? api),
          if (sync != null) ...[
            syncApiClientProvider.overrideWithValue(sync),
            isAuthenticatedProvider2.overrideWithValue(true),
            isOnlineProvider.overrideWithValue(true),
            currentUserProvider2.overrideWithValue(
              const User(
                id: 'user-1',
                username: 'robin',
                email: 'robin@example.com',
                role: 'user',
              ),
            ),
          ],
          if (permissions != null)
            accountPermissionsProvider.overrideWith(
              () => _Permissions(permissions),
            ),
          foldersProvider.overrideWith(() => _Folders(listed)),
          conversationsProvider.overrideWith(_Listed.new),
          temporaryChatEnforcedProvider.overrideWith(
            (ref) => ref.watch(_ruledOut),
          ),
          chatMessagesProvider.overrideWith(_SeededMessages.new),
          activeConversationProvider.overrideWith(
            () => _SeededActive(
              temporary(
                id,
                folderId: folderId,
                messages: empty ? const <ChatMessage>[] : messages,
                chatParams: chatParams,
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(chatMessagesProvider.notifier)
          .setMessages(empty ? const <ChatMessage>[] : messages ?? transcript);
      // Auto-dispose: without a listener the toggle would reset between reads.
      container.listen(temporaryChatEnabledProvider, (_, _) {});
      container.read(temporaryChatEnabledProvider.notifier).set(true);
      return container;
    }

    test('a failed answer is saved without the name of its server', () async {
      final wire = _Wire();
      final realApi = ApiService(
        serverConfig: const ServerConfig(
          id: 'save-test',
          name: 'Harbour home',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
        authToken: 'synthetic-token',
      )..dio.httpClientAdapter = wire;
      final failure = AnswerFailure(
        AnswerErrorCode.refused,
        name: 'Harbour home',
        words: 'No.',
      );
      final ref = container(
        realApi: realApi,
        messages: [
          _message('user', 'Plan my week'),
          _message('assistant', '').copyWith(
            error: ChatMessageError(content: 'Refused.', failure: failure),
          ),
        ],
      );

      final outcome = await saveTemporaryChat(ref);

      check(outcome).equals(TemporaryChatSaveOutcome.saved);
      check(wire.sent.single)
        ..contains('Refused.')
        ..not((it) => it.contains('Harbour home'))
        ..not((it) => it.contains(kAnswerFailureKey));
      // This device still knows why.
      check(ref.read(activeConversationProvider)!.messages.last.error?.failure)
          .equals(failure);
    });

    test('an answer is saved with the name of its model, where it has one, in '
        'both of the chat\'s copies', () async {
      final wire = _Wire();
      final realApi = ApiService(
        serverConfig: const ServerConfig(
          id: 'save-test',
          name: 'Harbour home',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
        authToken: 'synthetic-token',
      )..dio.httpClientAdapter = wire;
      const agent = 'hermes:agent:default';
      final ref = container(
        realApi: realApi,
        messages: [
          _message('user', 'Plan my week'),
          _message('assistant', 'Named').copyWith(
            model: agent,
            metadata: const {'modelName': 'Skerry'},
          ),
          _message('assistant', 'Not named').copyWith(model: agent),
        ],
      );

      check(await saveTemporaryChat(ref)).equals(TemporaryChatSaveOutcome.saved);

      final chat = (jsonDecode(wire.sent.single) as Map)['chat'] as Map;
      final inHistory = ((chat['history'] as Map)['messages'] as Map).values;
      for (final copy in [inHistory, chat['messages'] as List]) {
        check({
          for (final message in copy.cast<Map>())
            if (message.containsKey('modelName'))
              message['content']: message['modelName'],
        }).deepEquals({'Named': 'Skerry'});
      }
    });

    test('the text of a document stays on this device', () async {
      final wire = _Wire();
      final realApi = ApiService(
        serverConfig: const ServerConfig(
          id: 'save-test',
          name: 'Harbour home',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
        authToken: 'synthetic-token',
      )..dio.httpClientAdapter = wire;
      final ref = container(
        realApi: realApi,
        messages: [
          _message('user', 'Read this').copyWith(
            files: const [
              {
                'source': 'direct_local',
                'name': 'tides.txt',
                'direct_extracted_text': 'High tide at six.',
              },
            ],
          ),
          _message('assistant', 'Sure'),
        ],
      );

      final outcome = await saveTemporaryChat(ref);

      check(outcome).equals(TemporaryChatSaveOutcome.saved);
      check(wire.sent.single)
        ..contains('tides.txt')
        ..not((it) => it.contains('High tide at six.'));
      // The chat's first pull finds it here.
      final kept = await ref
          .read(appDatabaseProvider)!
          .messagesDao
          .getForChat(ref.read(activeConversationProvider)!.id);
      check(kept.single.payload).contains('High tide at six.');
    });

    test('a successful save makes the chat a server conversation', () async {
      final ref = container(folderId: 'folder-1');

      final outcome = await saveTemporaryChat(ref);

      check(outcome).equals(TemporaryChatSaveOutcome.saved);
      check(api.created.single.title).equals('Plan my week');
      check(api.created.single.folderId).equals('folder-1');
      check(api.created.single.messages).length.equals(2);
      final active = ref.read(activeConversationProvider)!;
      check(active.id).equals('server-chat');
      check(active.messages).length.equals(2);
      check(ref.read(temporaryChatEnabledProvider)).isFalse();
    });

    // Deleted since, or the folder of the account the chat was started under.
    test("a folder the account does not have is left out", () async {
      final ref = container(folderId: 'folder-gone');

      check(await saveTemporaryChat(ref))
          .equals(TemporaryChatSaveOutcome.saved);
      check(api.created.single.folderId).isNull();
    });

    // The folder list is empty after a failed read too, without an error.
    for (final (what, readable, deleted) in [
      ('saved in the folder the store has', true, false),
      // Deleted here, and not on the server yet.
      ('saved in no folder when its own is deleted', true, true),
      ('not saved outside a folder nobody can read', false, false),
    ]) {
      test('with the folder list unread, a chat is $what', () async {
        final ref = container(folderId: 'folder-1', listed: false);
        final store = ref.read(appDatabaseProvider)!;
        await store.foldersDao.upsertServerFolder({
          'id': 'folder-1',
          'name': 'Work',
        });
        if (deleted) {
          await store.foldersDao.tombstoneFolderWithOutbox('folder-1');
        }
        if (!readable) await store.customStatement('DROP TABLE folders');

        final outcome = await saveTemporaryChat(ref);

        if (readable) {
          check(outcome).equals(TemporaryChatSaveOutcome.saved);
          check(api.created.single.folderId)
              .equals(deleted ? null : 'folder-1');
        } else {
          check(outcome).equals(TemporaryChatSaveOutcome.failed);
          check(api.created).isEmpty();
          final shown = ref.read(activeConversationProvider)!;
          check(shown.id).equals('local:temp-1');
          check(shown.folderId).equals('folder-1');
        }
      });
    }

    test('the settings a temporary chat was sent with follow it to the server chat', () async {
      final ref = container(
        chatParams: {'system': 'Be terse.', 'temperature': 0.2},
      );

      final outcome = await saveTemporaryChat(ref);

      check(outcome).equals(TemporaryChatSaveOutcome.saved);
      check(api.createdChatParams.single)
          .isNotNull()
          .deepEquals({'system': 'Be terse.', 'temperature': 0.2});
      check(ref.read(activeConversationProvider)!.chatParams)
          .deepEquals({'system': 'Be terse.', 'temperature': 0.2});
    });

    test(
      'a temporary chat with no settings creates a chat with none',
      () async {
        final ref = container();

        await saveTemporaryChat(ref);

        check(api.createdChatParams.single).isNull();
        check(ref.read(activeConversationProvider)!.chatParams).isEmpty();
      },
    );

    test('an empty transcript is skipped without a server call', () async {
      final ref = container(empty: true);

      final outcome = await saveTemporaryChat(ref);

      check(outcome).equals(TemporaryChatSaveOutcome.skipped);
      check(api.created).isEmpty();
      check(ref.read(temporaryChatEnabledProvider)).isTrue();
    });

    for (final left in [false, true]) {
      test('the files over the message box go along'
          '${left ? ', from a chat that is left by then' : ''}', () async {
        final gate = Completer<void>();
        final ref = container(withApi: _CreatingApi(gate: gate.future));
        ref
            .read(attachedFilesProvider.notifier)
            .addRemoteFile(
            FileInfo(
              id: 'file-1',
              filename: 'week.pdf',
              originalFilename: 'week.pdf',
              size: 3,
              mimeType: 'application/pdf',
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
          );
        Iterable<String?> shown() =>
            ref.read(attachedFilesProvider).map((file) => file.fileId);
        Conversation? aside;
        final saving = saveTemporaryChat(
          ref,
          onSavedAside: (saved) => aside = saved,
        );
        await api.requested.future;
        if (left) {
          ref
              .read(activeConversationProvider.notifier)
              .set(temporary('local:temp-2'));
          check(shown()).isEmpty();
        }
        gate.complete();
        await saving;

        if (aside case final saved?) {
          check(shown()).isEmpty();
          ref.read(draftBoxesProvider).opening(saved);
          ref.read(activeConversationProvider.notifier).set(saved);
        }
        check(ref.read(activeConversationProvider)!.id)
            .not((it) => it.startsWith('local:'));
        check(shown()).deepEquals(['file-1']);
      });
    }

    // The server has made the chat by then, as asked.
    for (final (what, deleted, open) in [
      ('a chat switched', false, 'local:temp-2'),
      ('a chat deleted', true, 'local:temp-1'),
    ]) {
      test('$what during the request stays so, and the saved one is in the '
          'list', () async {
        final gate = Completer<void>();
        final ref = container(withApi: _CreatingApi(gate: gate.future));
        await ref.read(conversationsProvider.future);

        Conversation? aside;
        var isDeleted = false;
        final saving = saveTemporaryChat(
          ref,
          isDeleted: () => isDeleted,
          onSavedAside: (saved) => aside = saved,
        );
        await api.requested.future;
        isDeleted = deleted;
        ref.read(activeConversationProvider.notifier).set(temporary(open));
        gate.complete();

        check(await saving).equals(TemporaryChatSaveOutcome.savedAside);
        check(aside?.id).equals('server-chat');
        check(ref.read(conversationsProvider).requireValue.map((c) => c.id))
            .contains('server-chat');
        check(ref.read(activeConversationProvider)!.id).equals(open);
        check(ref.read(temporaryChatEnabledProvider)).isTrue();
      });
    }

    group('a message deleted while the server makes the chat', () {
      // As a temporary chat holds them: a question knows its answer, an answer
      // not the next question.
      final birds = [
        _message('user', 'Two herons?').copyWith(
          metadata: const {
            'childrenIds': ['assistant-11'],
          },
        ),
        _message('assistant', 'Two herons.'),
        _message('user', 'Any gulls?').copyWith(
          contextSummary: 'They count herons.',
          metadata: const {
            'childrenIds': ['assistant-5'],
          },
        ),
        _message('assistant', 'Nine.'),
      ];
      const left = [('Any gulls?', null), ('Nine.', null)];
      List<(String, String?)> told(Iterable<ChatMessage> messages) => [
        for (final message in messages)
          (message.content, message.contextSummary),
      ];
      late _StepApi server;
      late FakeSyncApiClient sync;

      Future<ProviderContainer> start({
        bool offline = false,
        Map<String, dynamic>? permissions,
        List<ChatMessage>? messages,
        DatabaseManager? databases,
      }) async {
        server = _StepApi();
        sync = FakeSyncApiClient(FakeOpenWebUiServer());
        if (offline) sync.failWriteIds.addAll(['server-1', 'server-2']);
        final ref = container(
          withApi: server,
          messages: messages ?? birds,
          databases: databases,
          sync: sync,
          permissions: permissions,
        );
        await ref.read(conversationsProvider.future);
        return ref;
      }

      Future<void> delete(ProviderContainer ref, String text) =>
          deleteChatMessageGroup(ref, [
            ref
                .read(chatMessagesProvider)
                .firstWhere((message) => message.content == text)
                .id,
          ]);

      /// Chat [id] is out of the list, and the server is still to delete it.
      Future<void> checkWaits(ProviderContainer ref, String id) async {
        final store = ref.read(appDatabaseProvider)!;
        check((await store.chatsDao.getChat(id))?.deleted).equals(true);
        check((await store.outboxDao.pendingForChat(id)).map((op) => op.kind))
            .deepEquals(['deleteChat']);
      }

      for (final (deleted, switched, kept) in [
        ('Two herons?', false, left),
        ('Two herons.', false, [('Two herons?', null), ...left]),
        ('Two herons?', true, left),
      ]) {
        test('is gone from the saved chat too: $deleted'
            '${switched ? ', whose temporary one was left' : ''}', () async {
          final ref = await start();
          Conversation? aside;
          final saving = saveTemporaryChat(
            ref,
            onSavedAside: (saved) => aside = saved,
          );
          await server.asked(1);
          await delete(ref, deleted);
          if (switched) {
            ref
                .read(activeConversationProvider.notifier)
                .set(temporary('local:temp-2'));
          }
          server.answer(1);
          await server.asked(2);
          server.answer(2);

          check(await saving).equals(
            switched
                ? TemporaryChatSaveOutcome.savedAside
                : TemporaryChatSaveOutcome.saved,
          );
          check(told(server.created[1].messages)).deepEquals(kept);
          check(server.created[1].title).equals(kept.first.$1);
          await pumpEventQueue();
          check(sync.deleteChatCalls).equals(1);
          final store = ref.read(appDatabaseProvider)!;
          check(await store.chatsDao.getChat('server-1')).isNull();
          check(ref.read(conversationsProvider).requireValue.map((c) => c.id))
              .deepEquals(['server-2']);
          if (switched) {
            check(aside?.id).equals('server-2');
            return;
          }
          final shown = ref.read(activeConversationProvider)!;
          check(shown.id).equals('server-2');
          check(told(shown.messages)).deepEquals(kept);
        });
      }

      test('stays deleted in the temporary chat when the server is gone by '
          'then, and the chat it made goes once it is back', () async {
        final ref = await start(offline: true);
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        server.answer(1);
        await server.asked(2);
        server.refuse(2);

        check(await saving).equals(TemporaryChatSaveOutcome.failed);
        final shown = ref.read(activeConversationProvider)!;
        check(shown.id).equals('local:temp-1');
        check(told(shown.messages)).deepEquals(left);
        check(ref.read(temporaryChatEnabledProvider)).isTrue();
        check(ref.read(conversationsProvider).requireValue).isEmpty();
        await pumpEventQueue();
        await checkWaits(ref, 'server-1');

        sync.failWriteIds.clear();
        await ref.read(syncEngineProvider.notifier).drainNow();
        final store = ref.read(appDatabaseProvider)!;
        check(await store.chatsDao.getChat('server-1')).isNull();
        check(await store.outboxDao.pendingForChat('server-1')).isEmpty();
      });

      test('comes back rather than nothing is saved, when the temporary chat '
          'was left and the server refuses', () async {
        final ref = await start();
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        ref
            .read(activeConversationProvider.notifier)
            .set(temporary('local:temp-2'));
        server.answer(1);
        await server.asked(2);
        server.refuse(2);

        check(await saving).equals(TemporaryChatSaveOutcome.savedAside);
        check(ref.read(conversationsProvider).requireValue.map((c) => c.id))
            .deepEquals(['server-1']);
        await pumpEventQueue();
        check(sync.deleteChatCalls).equals(0);
      });

      test('and another while it makes it again: nothing is saved, and the '
          'temporary chat stays as it is', () async {
        final ref = await start(offline: true);
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        server.answer(1);
        await server.asked(2);
        await delete(ref, 'Nine.');
        server.answer(2);

        check(await saving).equals(TemporaryChatSaveOutcome.failed);
        check(server.created).length.equals(2);
        final shown = ref.read(activeConversationProvider)!;
        check(shown.id).equals('local:temp-1');
        check(told(shown.messages)).deepEquals([('Any gulls?', null)]);
        check(ref.read(conversationsProvider).requireValue).isEmpty();
        await pumpEventQueue();
        await checkWaits(ref, 'server-1');
        await checkWaits(ref, 'server-2');
      });

      // What the person does while the server makes the chat, the first time.
      void editGulls(ProviderContainer ref, {String? answer}) {
        final shown = ref.read(chatMessagesProvider);
        ref.read(chatMessagesProvider.notifier).setMessages([
          ...shown.take(2),
          _message('user', 'Any terns?').copyWith(id: 'user-terns'),
          _message(
            'assistant',
            answer ?? '',
          ).copyWith(id: 'assistant-terns', isStreaming: answer == null),
        ]);
      }

      const edited = [
        ('Two herons?', null),
        ('Two herons.', null),
        ('Any terns?', null),
        ('One.', null),
      ];

      test('or cut off by an edit is gone too, and what was asked instead is '
          'saved', () async {
        final ref = await start();
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        editGulls(ref, answer: 'One.');
        server.answer(1);
        await server.asked(2);
        server.answer(2);

        check(await saving).equals(TemporaryChatSaveOutcome.saved);
        check(told(server.created[1].messages)).deepEquals(edited);
        final shown = ref.read(activeConversationProvider)!;
        check(shown.id).equals('server-2');
        check(told(shown.messages)).deepEquals(edited);
      });

      for (final mayDelete in [true, false]) {
        test(
          'or cut off by an edit whose answer still runs: the chat stays as '
          'it is${mayDelete ? '' : ', also where no chat may be deleted'}',
          () async {
            final ref = await start(
              offline: true,
              permissions: {
                'chat': {'delete': mayDelete},
              },
            );
            final saving = saveTemporaryChat(ref);
            await server.asked(1);
            editGulls(ref);
            server.answer(1);

            check(await saving).equals(TemporaryChatSaveOutcome.failed);
            check(server.created).length.equals(1);
            check(ref.read(activeConversationProvider)!.id)
                .equals('local:temp-1');
            check(ref.read(chatMessagesProvider).last.isStreaming).isTrue();
            await pumpEventQueue();
            if (mayDelete) {
              await checkWaits(ref, 'server-1');
            } else {
              // It can't go, so it is no secret.
              check(
                ref.read(conversationsProvider).requireValue.map((c) => c.id),
              ).deepEquals(['server-1']);
            }
          },
        );
      }

      test('while the text of a document is kept here is gone too', () async {
        final document = birds.first.copyWith(
          files: const [
            {
              'source': 'direct_local',
              'name': 'tides.txt',
              'direct_extracted_text': 'High tide at six.',
            },
          ],
        );
        final ref = await start(messages: [document, ...birds.skip(1)]);
        final store = ref.read(appDatabaseProvider)!;
        final held = Completer<void>();
        final keeping = Completer<void>();
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        final lock = store.transaction(() async {
          keeping.complete();
          await held.future;
        });
        await keeping.future;
        server.answer(1);
        await pumpEventQueue();
        check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
        await delete(ref, 'Nine.');
        held.complete();
        await lock;
        await server.asked(2);
        server.answer(2);

        check(await saving).equals(TemporaryChatSaveOutcome.saved);
        const kept = [
          ('Two herons?', null),
          ('Two herons.', null),
          ('Any gulls?', 'They count herons.'),
        ];
        check(told(server.created[1].messages)).deepEquals(kept);
        check(told(ref.read(activeConversationProvider)!.messages))
            .deepEquals(kept);
        final texts = await store.messagesDao.getForChat('server-2');
        check(texts.single.payload).contains('High tide at six.');
      });

      for (final serverRefuses in [false, true]) {
        test(
          'with a store that takes no delete: '
          '${serverRefuses ? 'nothing is called saved' : 'the server is asked at once'}',
          () async {
            final ref = await start();
            server.refusesDelete = serverRefuses;
            final store = ref.read(appDatabaseProvider)!;
            await store.customStatement('DROP TABLE outbox_ops');
            final saving = saveTemporaryChat(ref);
            await server.asked(1);
            await delete(ref, 'Two herons?');
            server.answer(1);
            await server.asked(2);
            server.answer(2);

            if (serverRefuses) {
              check(await saving).equals(TemporaryChatSaveOutcome.failed);
              final shown = ref.read(activeConversationProvider)!;
              check(shown.id).equals('local:temp-1');
              check(told(shown.messages)).deepEquals(left);
              await pumpEventQueue();
              check(
                ref.read(conversationsProvider).requireValue.map((c) => c.id),
              ).unorderedEquals(['server-1', 'server-2']);
            } else {
              check(await saving).equals(TemporaryChatSaveOutcome.saved);
              check(server.deleted).deepEquals(['server-1']);
              check(
                ref.read(conversationsProvider).requireValue.map((c) => c.id),
              ).deepEquals(['server-2']);
            }
          },
        );
      }

      for (final refused in [false, true]) {
        test('from an account whose database closes meanwhile: the first chat '
            'still waits there to be deleted'
            '${refused ? ', also once the save has failed' : ''}', () async {
          final folder = Directory.systemTemp.createTempSync('save-test');
          addTearDown(() => folder.deleteSync(recursive: true));
          final file = File('${folder.path}/account.db');
          final databases = DatabaseManager(
            openDatabase: (_) => AppDatabase(NativeDatabase(file)),
            databaseDirectory: () async => folder,
          );
          final ref = await start(offline: true, databases: databases);
          final saving = saveTemporaryChat(ref);
          await server.asked(1);
          await delete(ref, 'Two herons?');
          server.answer(1);
          await server.asked(2);
          // As a switch to another account has it closed.
          final closed = databases.closeActive();
          await pumpEventQueue();
          refused ? server.refuse(2) : server.answer(2);

          check(await saving).equals(
            refused
                ? TemporaryChatSaveOutcome.failed
                : TemporaryChatSaveOutcome.saved,
          );
          check(server.deleted).isEmpty();
          await closed;
          final again = AppDatabase(NativeDatabase(file));
          addTearDown(again.close);
          check((await again.chatsDao.getChat('server-1'))?.deleted)
              .equals(true);
          check(
            (await again.outboxDao.pendingForChat('server-1'))
                .map((op) => op.kind),
          ).deepEquals(['deleteChat']);
        });
      }

      test('stays in the first chat when another device wrote in it, and both '
          'are listed', () async {
        final ref = await start();
        server.turnElsewhere = 'user-elsewhere';
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        server.answer(1);
        await server.asked(2);
        server.answer(2);

        check(await saving).equals(TemporaryChatSaveOutcome.saved);
        check(told(ref.read(activeConversationProvider)!.messages))
            .deepEquals(left);
        check(ref.read(conversationsProvider).requireValue.map((c) => c.id))
            .unorderedEquals(['server-1', 'server-2']);
        await pumpEventQueue();
        check(sync.deleteChatCalls).equals(0);
      });

      test('and the page cleared as it goes to a new chat: what was left is '
          'saved', () async {
        final ref = await start();
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        // As the page's own New Chat does, in this order.
        ref.read(chatMessagesProvider.notifier).setMessages(const []);
        ref.read(activeConversationProvider.notifier).clear();
        server.answer(1);
        await server.asked(2);
        server.answer(2);

        check(await saving).equals(TemporaryChatSaveOutcome.savedAside);
        check(told(server.created[1].messages)).deepEquals(left);
      });

      // Left before the save has ended, the chat would be nowhere.
      for (final (last, changedAgain) in [
        ('server-1', false),
        ('server-2', true),
      ]) {
        for (final byServer in [false, true]) {
          test('and the save ends before its last copy goes: $last, deleted '
              'by ${byServer ? 'the server' : 'the outbox'}', () async {
            final deletes = _Deletes();
            final databases = DatabaseManager(
              openDatabase: (_) =>
                  AppDatabase(NativeDatabase.memory().interceptWith(deletes)),
              databaseDirectory: () async => Directory.systemTemp,
            );
            final ref = await start(databases: databases);
            if (byServer) {
              await ref
                  .read(appDatabaseProvider)!
                  .customStatement('DROP TABLE outbox_ops');
            }
            var ended = false;
            bool? endedFirst;
            void leave(String id) {
              if (id != last) return;
              endedFirst ??= ended;
              ref
                  .read(activeConversationProvider.notifier)
                  .set(temporary('local:temp-2'));
            }

            if (byServer) {
              server.onDelete = leave;
            } else {
              deletes.onDelete = leave;
            }
            final saving = saveTemporaryChat(ref)
                .whenComplete(() => ended = true);
            await server.asked(1);
            await delete(ref, 'Two herons?');
            server.answer(1);
            await server.asked(2);
            if (changedAgain) {
              await delete(ref, 'Nine.');
              server.answer(2);
            } else {
              server.refuse(2);
            }

            check(await saving).equals(TemporaryChatSaveOutcome.failed);
            await pumpEventQueue();
            check(endedFirst).equals(true);
          });
        }
      }

      test('comes back for an account that may not delete chats', () async {
        final ref = await start(
          permissions: {
            'chat': {'delete': false},
          },
        );
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        server.answer(1);

        check(await saving).equals(TemporaryChatSaveOutcome.saved);
        check(server.created).length.equals(1);
        final shown = ref.read(activeConversationProvider)!;
        check(shown.id).equals('server-1');
        check(told(shown.messages)).deepEquals(told(birds));
        await pumpEventQueue();
        check(sync.deleteChatCalls).equals(0);
      });

      test('and every other one too: no chat is saved', () async {
        final ref = await start(offline: true);
        final saving = saveTemporaryChat(ref);
        await server.asked(1);
        await delete(ref, 'Two herons?');
        await delete(ref, 'Any gulls?');
        server.answer(1);

        check(await saving).equals(TemporaryChatSaveOutcome.skipped);
        check(server.created).length.equals(1);
        check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
        await pumpEventQueue();
        await checkWaits(ref, 'server-1');
      });
    });

    test('another account during the request drops the save', () async {
      final gate = Completer<void>();
      final ref = container(withApi: _CreatingApi(gate: gate.future));

      final saving = saveTemporaryChat(
        ref,
        onSavedAside: (_) => fail('told of the last account'),
      );
      await api.requested.future;
      ref.invalidate(openWebUiAuthSessionEpochProvider);
      gate.complete();

      check(await saving).equals(TemporaryChatSaveOutcome.skipped);
      check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
    });

    test('a database that does not open fails the save, and the chat stays '
        'temporary', () async {
      final ref = container(
        store: appDatabaseProvider.overrideWith(
          (ref) => throw StateError('disk full'),
        ),
      );

      check(await saveTemporaryChat(ref))
          .equals(TemporaryChatSaveOutcome.failed);
      check(api.created).isEmpty();
      check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
    });

    test('a rule against it that arrives during the save stops it', () async {
      final ref = container();
      final saving = saveTemporaryChat(ref);
      ref.read(_ruledOut.notifier).arrive();
      check(await saving).equals(TemporaryChatSaveOutcome.failed);
      check(api.created).isEmpty();
      check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
    });

    test(
      'a page that goes while the server is asked leaves its chat saved, one '
      'that went before does not',
      () async {
        final gate = Completer<void>();
        final ref = container(withApi: _CreatingApi(gate: gate.future));
        check(await saveTemporaryChat(ref, isCurrentOwner: () => false))
            .equals(TemporaryChatSaveOutcome.skipped);
        check(api.created).isEmpty();

        var pageThere = true;
        final saving = saveTemporaryChat(ref, isCurrentOwner: () => pageThere);
        await api.requested.future;
        pageThere = false;
        gate.complete();

        check(await saving).equals(TemporaryChatSaveOutcome.saved);
        check(ref.read(activeConversationProvider)!.id).equals('server-chat');
      },
    );

    test(
      'a refused save reports failure and leaves the chat temporary',
      () async {
        final ref = container(withApi: _CreatingApi(fails: true));

        final outcome = await saveTemporaryChat(ref);

        check(outcome).equals(TemporaryChatSaveOutcome.failed);
        check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
        check(ref.read(temporaryChatEnabledProvider)).isTrue();
      },
    );
  });
}

final _ruledOut = NotifierProvider<_RuledOut, bool>(_RuledOut.new);

class _RuledOut extends Notifier<bool> {
  @override
  bool build() => false;

  void arrive() => state = true;
}

class _Folders extends Folders {
  _Folders(this.listed);
  final bool listed;

  @override
  Future<List<Folder>> build() async => [
    if (listed) const Folder(id: 'folder-1', name: 'Work'),
  ];
}

class _SeededMessages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [];

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }
}

class _SeededActive extends ActiveConversationNotifier {
  _SeededActive(this._conversation);

  final Conversation _conversation;

  @override
  Conversation? build() => _conversation;
}

class _Listed extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

class _CreatingApi extends ApiService {
  _CreatingApi({this.gate, this.fails = false})
    : super(
        serverConfig: const ServerConfig(
          id: 'save-test',
          name: 'Save test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );

  final Future<void>? gate;
  final bool fails;

  /// Completes when [createConversation] is called, so a test can change
  /// ownership while the request is really in flight.
  final requested = Completer<void>();
  final created =
      <({String title, List<ChatMessage> messages, String? folderId})>[];
  final createdChatParams = <Map<String, dynamic>?>[];

  @override
  Future<Conversation> createConversation({
    required String title,
    required List<ChatMessage> messages,
    String? model,
    bool onDirectConnection = false,
    String? systemPrompt,
    String? folderId,
    Map<String, dynamic>? chatParams,
  }) async {
    created.add((title: title, messages: messages, folderId: folderId));
    createdChatParams.add(chatParams);
    if (!requested.isCompleted) requested.complete();
    await gate;
    if (fails) throw StateError('server refused');
    return Conversation(
      id: 'server-chat',
      title: title,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      folderId: folderId,
    );
  }
}

/// A server that makes `server-1`, `server-2`, each once it is told to.
class _StepApi extends _CreatingApi {
  final _asked = [Completer<void>(), Completer<void>()];
  final _answers = [Completer<void>(), Completer<void>()];

  /// Completes when the [nth] chat has been asked for.
  Future<void> asked(int nth) => _asked[nth - 1].future;
  void answer(int nth) => _answers[nth - 1].complete();
  void refuse(int nth) =>
      _answers[nth - 1].completeError(StateError('server gone'));

  @override
  Future<Conversation> createConversation({
    required String title,
    required List<ChatMessage> messages,
    String? model,
    bool onDirectConnection = false,
    String? systemPrompt,
    String? folderId,
    Map<String, dynamic>? chatParams,
  }) async {
    final made = await super.createConversation(
      title: title,
      messages: messages,
      folderId: folderId,
      chatParams: chatParams,
    );
    final nth = created.length;
    _asked[nth - 1].complete();
    await _answers[nth - 1].future;
    return made.copyWith(id: 'server-$nth');
  }

  /// A turn another device adds to the first chat.
  String? turnElsewhere;
  bool refusesDelete = false;
  void Function(String id)? onDelete;
  final deleted = <String>[];

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final messages = created[int.parse(id.split('-').last) - 1].messages;
    return {
      'id': id,
      'chat': {
        'history': {
          'messages': {
            for (final messageId in [
              for (final message in messages) message.id,
              if (id == 'server-1') ?turnElsewhere,
            ])
              messageId: {'id': messageId, 'role': 'user', 'content': ''},
          },
        },
      },
    };
  }

  @override
  Future<void> deleteConversation(String id) async {
    onDelete?.call(id);
    if (refusesDelete) throw StateError('server refused');
    deleted.add(id);
  }
}

/// Tells of a chat's delete as it is written, in its transaction.
class _Deletes extends QueryInterceptor {
  void Function(String id)? onDelete;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.startsWith('UPDATE "chats" SET') &&
        statement.contains('"deleted" = ?')) {
      onDelete?.call(args.last! as String);
    }
    return executor.runUpdate(statement, args);
  }
}

class _Permissions extends AccountPermissions {
  _Permissions(this._answer);

  final Map<String, dynamic> _answer;

  @override
  Map<String, dynamic>? build() => _answer;
}

/// A server that creates every chat, and what it was sent.
class _Wire implements HttpClientAdapter {
  final sent = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    sent.add(await utf8.decodeStream(requestStream!));
    return ResponseBody.fromString(
      jsonEncode({
        'id': 'server-chat',
        'title': 'Plan my week',
        'chat': <String, dynamic>{},
        'created_at': 1767225600,
        'updated_at': 1767225600,
      }),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _MemoryDatabaseOpener implements DatabaseOpenerPort {
  @override
  QueryExecutor open(String serverId) => NativeDatabase.memory();

  @override
  Future<Directory> databaseDirectory() async => Directory.systemTemp;
}
