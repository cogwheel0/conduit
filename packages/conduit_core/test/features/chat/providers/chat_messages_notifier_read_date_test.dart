import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

/// The chat as the server has it at [updatedAt]: its [messages] one after
/// another, a question first, and its settings.
ChatRows _copy(
  int updatedAt,
  List<String> messages, {
  Map<String, dynamic>? params,
  Map<String, dynamic> terminal = const {},
}) =>
    ChatBlobMapper.blobToRows(
      chatId: 'c1',
      title: 'Birds',
      createdAt: 1,
      updatedAt: updatedAt,
      blob: {
        'title': 'Birds',
        'params': ?params,
        ...terminal,
        'history': {
          'currentId': 'm${messages.length - 1}',
          'messages': {
            for (final (index, content) in messages.indexed)
              'm$index': {
                'id': 'm$index',
                'parentId': index == 0 ? null : 'm${index - 1}',
                'childrenIds': [
                  if (index < messages.length - 1) 'm${index + 1}',
                ],
                'role': index.isEven ? 'user' : 'assistant',
                'content': content,
                if (index.isOdd) 'done': true,
                'timestamp': index + 1,
              },
          },
        },
      },
    );

class _Terminals extends Fake implements TerminalService {
  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => [
    for (final id in ['kiln', 'loom', 'quay', _shed])
      TerminalServerInfo(
        kind: id == _shed
            ? TerminalServerKind.direct
            : TerminalServerKind.system,
        selectionId: id,
        systemServerId: id,
        baseUrl: Uri.parse('https://terminals.example.test/$id'),
      ),
  ];
}

class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'heron',
          name: 'Heron',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  /// While set, the settings a send prepares with are on their way.
  Completer<void>? holdSettings;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await holdSettings?.future;
    return const {};
  }

  /// While set, the list of the chat's running tasks is on its way.
  Completer<void>? holdTasks;
  int tasksAsked = 0;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    tasksAsked += 1;
    await holdTasks?.future;
    return const [];
  }
}

class _UnreadableTools extends SelectedToolIds {
  @override
  List<String> build() => throw StateError('the tools could not be read');
}

/// Readable until [fail]: a send reads the filters after its settings.
class _FailingFilters extends SelectedFilterIds {
  bool _failed = false;

  @override
  List<String> build() =>
      _failed ? throw StateError('the filters could not be read') : const [];

  void fail() {
    _failed = true;
    ref.invalidateSelf();
  }
}

ChatMessage _message(String id, String role, String content) => ChatMessage(
  id: id,
  role: role,
  content: content,
  timestamp: DateTime(2026),
);

/// The page over [api], where a send gives up after [_failFilters].
ProviderContainer _regenerating(AppDatabase db, _Api api) {
  final container = ProviderContainer(
    overrides: [
      ...openWebUiStorageOpenOverrides(database: db),
      isAuthenticatedProvider2.overrideWithValue(true),
      reviewerModeProvider.overrideWithValue(false),
      currentUserProvider2.overrideWithValue(
        const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
      ),
      apiServiceProvider.overrideWithValue(api),
      socketServiceProvider.overrideWithValue(null),
      selectedModelProvider.overrideWithValue(
        const Model(
          id: 'model-0',
          name: 'Model 0',
          filters: [ToggleFilter(id: 'nests', name: 'Nests')],
        ),
      ),
      selectedFilterIdsProvider.overrideWith(_FailingFilters.new),
    ],
  );
  addTearDown(container.dispose);
  container.listen(chatMessagesProvider, (_, _) {});
  return container;
}

void _failFilters(ProviderContainer container) =>
    (container.read(selectedFilterIdsProvider.notifier) as _FailingFilters)
        .fail();

const _said = ['Robin?', 'robin'];

/// A terminal of the account's own.
const _shed = 'https://shed.example.test';

// The page takes newer messages from the store, which the open chat's own
// list does not follow. A change beside the messages carries that list on.
void main() {
  for (final (name, opened, stored) in <(String, List<String>, List<String>)>[
    (
      'the text of an earlier answer',
      ['Robin?', '', 'Wren?'],
      ['Robin?', 'robin', 'Wren?'],
    ),
    ('the text of the last answer', ['Robin?', ''], ['Robin?', 'robin']),
    (
      'an answer written since',
      ['Robin?', 'robin', 'Wren?'],
      ['Robin?', 'robin', 'Wren?', 'wren'],
    ),
  ]) {
    test('the open chat keeps $name when it is marked read', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.chatsDao.mergeServerChat(server: _copy(10, opened));
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          currentUserProvider2.overrideWithValue(
            const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
          ),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.listen(chatMessagesProvider, (_, _) {});
      final chat = container.read(activeConversationProvider.notifier);
      List<String> page() => [
        for (final message in container.read(chatMessagesProvider))
          message.content,
      ];
      chat.set(
        withChatStorageProvenance(
          assembleConversation(
            (await db.chatsDao.getChat('c1'))!,
            await db.messagesDao.getForChat('c1'),
          ),
          ChatStorageKind.openWebUi,
        ),
      );
      check(page()).deepEquals(opened);
      // Watched before the store changes.
      await pumpEventQueue();
      await db.chatsDao.mergeServerChat(server: _copy(20, stored));
      await pumpEventQueue(times: 100);
      check(page()).deepEquals(stored);

      chat.set(
        container
            .read(activeConversationProvider)!
            .copyWith(lastReadAt: DateTime(2026)),
      );
      await pumpEventQueue(times: 100);
      check(page()).deepEquals(stored);
    });
  }

  test('an earlier answer shown in part is taken once it is finished, while '
      'the last one is written', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.mergeServerChat(
      server: _copy(10, ['Robin?', 'rob', 'Wren?', '']),
    );
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        currentUserProvider2.overrideWithValue(
          const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
        ),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..read(activeConversationProvider.notifier).set(
        withChatStorageProvenance(
          assembleConversation(
            (await db.chatsDao.getChat('c1'))!,
            await db.messagesDao.getForChat('c1'),
          ),
          ChatStorageKind.openWebUi,
        ),
      );
    await pumpEventQueue();
    final notifier = container.read(chatMessagesProvider.notifier);
    notifier
      ..setMessages([
        for (final message in container.read(chatMessagesProvider))
          message.copyWith(
            isStreaming: message.role == 'assistant',
            content: message.id == 'm3' ? 'wr' : message.content,
          ),
      ])
      ..setSocketSubscriptions('m3', [() {}]);

    await db.chatsDao.mergeServerChat(
      server: _copy(20, ['Robin?', 'robin', 'Wren?', '']),
    );
    await pumpEventQueue(times: 100);
    check([
      for (final message in container.read(chatMessagesProvider))
        (message.content, message.isStreaming),
    ]).deepEquals([
      ('Robin?', false),
      ('robin', false),
      ('Wren?', false),
      ('wr', true),
    ]);
  });

  /// The chat 'c1', open, with the effort Low, and what its effort is.
  Future<(AppDatabase, ActiveConversationNotifier, Object? Function())>
  openedWithLow() async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.mergeServerChat(
      server: _copy(10, _said, params: {'reasoning_effort': 'low'}),
    );
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        currentUserProvider2.overrideWithValue(
          const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
        ),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container.listen(chatMessagesProvider, (_, _) {});
    final chat = container.read(activeConversationProvider.notifier);
    chat.set(
      withChatStorageProvenance(
        assembleConversation(
          (await db.chatsDao.getChat('c1'))!,
          await db.messagesDao.getForChat('c1'),
        ),
        ChatStorageKind.openWebUi,
      ),
    );
    await pumpEventQueue();
    return (
      db,
      chat,
      () => container
          .read(activeConversationProvider)!
          .chatParams['reasoning_effort'],
    );
  }

  test('the open chat takes settings that another device changed', () async {
    final (db, _, effort) = await openedWithLow();
    check(effort()).equals('low');
    await db.chatsDao.mergeServerChat(
      server: _copy(20, _said, params: {'reasoning_effort': 'high'}),
    );
    await pumpEventQueue(times: 100);
    check(effort()).equals('high');
  });

  // The chat's page can open on the copy kept here, from before it was put on
  // another terminal in the browser.
  for (final (what, was, now, shown) in [
    ('another', {'machine_id': 'kiln'}, {'machine_id': 'loom'}, 'loom'),
    ('one', const <String, String?>{}, {'terminal_id': 'loom'}, 'loom'),
    ('none', {'machine_id': 'kiln'}, {'machine_id': null}, null),
    ('nothing', {'machine_id': 'kiln'}, const <String, String?>{}, null),
    // No server that keeps a chat's terminal takes one of the account's own.
    ('none', {'machine_id': 'kiln'}, {'terminal_id': _shed}, null),
  ]) {
    test('the open chat is on $what that it was put on in the browser, once '
        'its copy is here, unless one was picked in it', () async {
      for (final picked in [false, true]) {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        await db.chatsDao.mergeServerChat(
          server: _copy(10, _said, terminal: was),
        );
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            currentUserProvider2.overrideWithValue(
              const User(
                id: 'me',
                username: 'ada',
                email: 'a@b.c',
                role: 'user',
              ),
            ),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            selectedModelProvider.overrideWithValue(
              const Model(id: 'model-0', name: 'Model 0'),
            ),
            terminalServiceProvider.overrideWithValue(_Terminals()),
          ],
        );
        addTearDown(container.dispose);
        container
          ..listen(chatMessagesProvider, (_, _) {})
          ..listen(modelTerminalAutoSelectionProvider, (_, _) {})
          ..read(activeConversationProvider.notifier).set(
            withChatStorageProvenance(
              assembleConversation(
                (await db.chatsDao.getChat('c1'))!,
                await db.messagesDao.getForChat('c1'),
              ),
              ChatStorageKind.openWebUi,
            ),
          );
        await pumpEventQueue();
        String? terminal() => container.read(selectedTerminalIdProvider);
        check(terminal()).equals(was['machine_id']);
        if (picked) {
          container.read(selectedTerminalIdProvider.notifier).set('quay');
        }

        await db.chatsDao.mergeServerChat(
          server: _copy(20, _said, terminal: now),
        );
        await pumpEventQueue(times: 100);
        check(because: 'picked: $picked', terminal())
            .equals(picked ? 'quay' : shown);
      }
    });
  }

  test('settings saved here while such a copy is read stay, whenever that is',
      () async {
    for (var moment = 0; moment < 30; moment++) {
      final (db, chat, effort) = await openedWithLow();
      await db.chatsDao.mergeServerChat(
        server: _copy(20, _said, params: {'reasoning_effort': 'high'}),
      );
      await pumpEventQueue(times: moment);
      final saved = await db.chatsDao.patchChatParamsWithOutbox(
        'c1',
        set: {'reasoning_effort': 'minimal'},
        updatedAt: 30,
      );
      chat.set(chat.state!.copyWith(chatParams: saved!));
      await pumpEventQueue(times: 100);
      check(because: 'after $moment turns', effort()).equals('minimal');
    }
  });

  // Regenerate and an edit take messages off the page before they are ready to
  // send. Whoever took them off puts them back when nothing goes out.
  for (final (name, run)
      in <(String, Future<Object?> Function(ProviderContainer))>[
        ('Regenerate', (c) => c.read(regenerateLastMessageProvider)()),
        (
          'an edit sent again',
          (c) => resendEditedUserMessage(c, messageId: 'm0', newText: 'Rook?'),
        ),
      ]) {
    test('$name that cannot get ready leaves the page as it was', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      const shown = ['Robin?', 'robin', 'Wren?', 'wren'];
      await db.chatsDao.mergeServerChat(server: _copy(10, shown));
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
          ),
          apiServiceProvider.overrideWithValue(_Api()),
          socketServiceProvider.overrideWithValue(null),
          selectedModelProvider.overrideWithValue(
            const Model(id: 'model-0', name: 'Model 0'),
          ),
          selectedToolIdsProvider.overrideWith(_UnreadableTools.new),
        ],
      );
      addTearDown(container.dispose);
      container.listen(chatMessagesProvider, (_, _) {});
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              assembleConversation(
                (await db.chatsDao.getChat('c1'))!,
                await db.messagesDao.getForChat('c1'),
              ),
              ChatStorageKind.openWebUi,
            ),
          );
      await pumpEventQueue();
      final before = container.read(chatMessagesProvider);

      await check(run(container)).throws<Object>();
      check(container.read(chatMessagesProvider)).deepEquals(before);
    });
  }

  // The tasks are asked for when the chat opens, and the list comes while the
  // regeneration prepares: it finishes the earlier answer, which must not
  // pass for the page having moved on.
  Future<void> regenerateM3(ProviderContainer c) =>
      regenerateHistoricalMessageById(c, 'm3');
  for (final (name, later, regenerate) in [
    ('the chat ends in an answer', <ChatMessage>[], regenerateM3),
    ('it ends in a question', [_message('m4', 'user', 'Rook?')], regenerateM3),
    (
      'it was asked of the last answer',
      <ChatMessage>[],
      (ProviderContainer c) => c.read(regenerateLastMessageProvider)(),
    ),
  ]) {
    test('a regeneration that gives up shows its answer again when an earlier '
        'one is found finished meanwhile, and $name', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final api = _Api()
        ..holdSettings = Completer<void>()
        ..holdTasks = Completer<void>();
      final container = _regenerating(db, api);
      final chat = container.read(activeConversationProvider.notifier);
      chat.set(
        withChatStorageProvenance(
          Conversation(
            id: 'c1',
            title: 'Birds',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
            messages: [
              _message('m0', 'user', 'Robin?'),
              _message('m1', 'assistant', 'rob').copyWith(
                metadata: const {
                  kMessageUnfinishedAnswersMetadataKey: ['m1'],
                },
              ),
              _message('m2', 'user', 'Wren?'),
              _message('m3', 'assistant', 'wren'),
              ...later,
            ],
          ),
          ChatStorageKind.openWebUi,
        ),
      );
      await pumpEventQueue();
      check(api.tasksAsked).equals(1);
      final before = container.read(chatMessagesProvider);

      final regenerating = regenerate(container);
      await pumpEventQueue();
      check(container.read(chatMessagesProvider).last.metadata)
          .isNotNull()['archivedVariant']
          .equals(true);
      api.holdTasks!.complete();
      await pumpEventQueue();
      _failFilters(container);
      api.holdSettings!.complete();
      await check(regenerating).throws<Object>();
      // The answer is back, and the earlier one shows finished at once.
      check(container.read(chatMessagesProvider)).deepEquals([
        before.first,
        before[1].copyWith(metadata: const {}),
        ...before.skip(2),
      ]);
      check(api.tasksAsked).equals(1);
    });
  }

  test('an answer found finished shows it while a regeneration prepares in '
      'the chat open before', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final api = _Api()..holdSettings = Completer<void>();
    final container = _regenerating(db, api);
    final chat = container.read(activeConversationProvider.notifier);
    Conversation open(String id, {required bool unfinished}) =>
        withChatStorageProvenance(
          Conversation(
            id: id,
            title: 'Birds',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
            messages: [
              _message('$id-0', 'user', 'Robin?'),
              _message('$id-1', 'assistant', 'rob').copyWith(
                metadata: {
                  if (unfinished)
                    kMessageUnfinishedAnswersMetadataKey: ['$id-1'],
                },
              ),
              _message('$id-2', 'user', 'Wren?'),
              _message('$id-3', 'assistant', 'wren'),
            ],
          ),
          ChatStorageKind.openWebUi,
        );
    chat.set(open('c1', unfinished: false));
    await pumpEventQueue();
    final regenerating = regenerateHistoricalMessageById(container, 'c1-3');
    await pumpEventQueue();

    chat.set(open('c2', unfinished: true));
    await pumpEventQueue();
    check(container.read(chatMessagesProvider)[1].metadata ?? const {})
        .not((it) => it.containsKey(kMessageUnfinishedAnswersMetadataKey));

    _failFilters(container);
    api.holdSettings!.complete();
    await regenerating.catchError((Object _) {});
  });

  // Held off while the answer it would bring back is being replaced.
  test('a newer list that comes while a regeneration prepares is taken with '
      'the next change once that fails', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.mergeServerChat(server: _copy(10, ['Robin?', 'robin']));
    final api = _Api()..holdSettings = Completer<void>();
    final container = _regenerating(db, api);
    final chat = container.read(activeConversationProvider.notifier);
    String answer() => container.read(chatMessagesProvider).last.content;
    chat.set(
      withChatStorageProvenance(
        assembleConversation(
          (await db.chatsDao.getChat('c1'))!,
          await db.messagesDao.getForChat('c1'),
        ),
        ChatStorageKind.openWebUi,
      ),
    );
    await pumpEventQueue();

    final regenerating = regenerateHistoricalMessageById(container, 'm1');
    await pumpEventQueue();
    final open = container.read(activeConversationProvider)!;
    chat.set(
      open.copyWith(
        messages: [
          open.messages.first,
          open.messages.last.copyWith(content: 'a robin'),
        ],
      ),
    );
    check(answer()).equals('robin');
    _failFilters(container);
    api.holdSettings!.complete();
    await check(regenerating).throws<Object>();
    check(answer()).equals('robin');

    void markRead(int day) => chat.set(
      container
          .read(activeConversationProvider)!
          .copyWith(lastReadAt: DateTime(2026, 1, day)),
    );
    markRead(1);
    check(answer()).equals('a robin');

    // Taken now: the page goes past it, and it does not come back.
    await db.chatsDao.mergeServerChat(
      server: _copy(20, ['Robin?', 'a red robin']),
    );
    await pumpEventQueue(times: 100);
    check(answer()).equals('a red robin');
    markRead(2);
    check(answer()).equals('a red robin');
  });
}
