import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/temporary_chat_save.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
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
    }) {
      api = withApi ?? _CreatingApi();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          databaseOpenerProvider.overrideWithValue(_MemoryDatabaseOpener()),
          apiServiceProvider.overrideWithValue(realApi ?? api),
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
          .setMessages(
            empty ? const <ChatMessage>[] : messages ?? transcript,
          );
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

    test('what the server made of a long chat goes with it', () async {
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
          _message('user', 'Plan my week')
              .copyWith(contextSummary: 'A week by the harbour.'),
          _message('assistant', 'Sure'),
        ],
      );

      check(await saveTemporaryChat(ref))
          .equals(TemporaryChatSaveOutcome.saved);
      check(wire.sent.single)
          .contains('"contextSummary":"A week by the harbour."');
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

    test('a rule against it that arrives during the save stops it', () async {
      final ref = container();
      final saving = saveTemporaryChat(ref);
      ref.read(_ruledOut.notifier).arrive();
      check(await saving).equals(TemporaryChatSaveOutcome.failed);
      check(api.created).isEmpty();
      check(ref.read(activeConversationProvider)!.id).equals('local:temp-1');
    });

    test('a page that goes while the server is asked leaves its chat saved, one '
        'that went before does not', () async {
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
    });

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
