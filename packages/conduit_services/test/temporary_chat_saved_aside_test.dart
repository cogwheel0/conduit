@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show deleteConversation;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

const _temporary = 'local:passing';

/// Save Chat on a temporary chat that only the app has open, which the app
/// closes while the server makes the saved one.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late DirectFilesService files;
  late TurnsService turns;
  late ChatsService chats;
  late Directory held;
  late List<Object?> moved;
  void Function(String id)? onMoved;

  Iterable<File> onDisk() => held
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => !file.path.endsWith('.owner'));

  Conversation? open() => runtime.container.read(activeConversationProvider);

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('saved-aside');
    addTearDown(() => temporary.deleteSync(recursive: true));
    held = Directory('${temporary.path}/held')..createSync();
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const ['harbor-model'];
    final events = EventBus();
    moved = [];
    onMoved = null;
    addTearDown(
      events.tap((event, _, payload) {
        if (event != ConduitEvents.routeRemap) return;
        moved.add(payload['toId']);
        onMoved?.call(payload['toId'] as String);
      }),
    );
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: held,
    );
    addTearDown(files.dispose);
    turns = TurnsService(
      runtime.container,
      events,
      directFiles: files,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await readSettled(runtime.container, modelsProvider.future);
    await accountStorageOpen(runtime);
    chats =
        ChatsService(
            runtime.container,
            events: events,
            temporary: turns.temporary,
          )
          ..turns = turns
          ..directFiles = files;
    addTearDown(chats.dispose);

    final now = DateTime.utc(2026, 12, 26);
    ChatMessage message(String role, String content) => ChatMessage(
      id: role,
      role: role,
      content: content,
      timestamp: now,
      model: 'harbor-model',
    );
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: _temporary,
            title: '',
            createdAt: now,
            updatedAt: now,
            messages: [
              message('user', 'A passing thought'),
              message('assistant', 'Noted.'),
            ],
          ),
        );
  });

  /// Save Chat with the request for the new chat at the server, and what lets
  /// the server make it.
  Future<(Future<ChatForked>, Completer<void>)> savingAtServer() async {
    final made = owui.chats.holdNewChats = Completer<void>();
    addTearDown(() {
      if (!made.isCompleted) made.complete();
    });
    final saving = turns.saveTemporary(_temporary);
    await owui.chats.newChatAsked.future;
    return (saving, made);
  }

  for (final left in [false, true]) {
    test('takes the words of its box as soon as its new id is told'
        '${left ? ', left by then' : ''}', () async {
      final drafts = DraftsService(
        runtime.container,
        temporary: turns.temporary,
        windowsPickModels: true,
      );
      final kept = Completer<Draft>();
      onMoved = (id) =>
          kept.complete(drafts.save(DraftSave(chatId: id, text: 'And low?')));
      final (saving, made) = await savingAtServer();
      if (left) {
        runtime.container.read(activeConversationProvider.notifier).clear();
      }
      made.complete();
      final saved = (await saving).chatId;
      check((await kept.future).stored).isTrue();
      check((await drafts.get(DraftRef(chatId: saved))).text)
          .equals('And low?');
    });
  }

  test('goes on as the saved chat, with what is held for it, and a delete by '
      'its old id is the saved one\'s', () async {
    final direct = runtime.container
        .read(directModelRegistryProvider)
        .replaceProfileModels(
          DirectConnectionProfile(
            id: 'shed',
            name: 'Shed',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://shed.example',
          ),
          [DirectRemoteModel(id: 'reed')],
        )
        .single;
    await files.hold(
      name: 'tides.txt',
      bytes: utf8.encode('High at six.'),
      model: direct,
      chatId: _temporary,
      chat: open(),
    );
    check(onDisk()).length.equals(1);
    final (saving, made) = await savingAtServer();
    runtime.container.read(activeConversationProvider.notifier).clear();
    made.complete();
    final saved = (await saving).chatId;
    check(moved).deepEquals([saved]);
    check(owui.chats.stored.keys).deepEquals([saved]);

    await files.releaseChat(_temporary);
    check(onDisk()).length.equals(1);
    final released = Completer<void>();
    files.onReleased = (_) => released.complete();
    await chats.delete(_temporary);
    // Its files go once the server has taken the delete.
    await released.future;
    await files.release(const []);
    check(onDisk()).isEmpty();
    check(owui.chats.stored).isEmpty();
  });

  for (final (how, delete) in <(String, Future<void> Function())>[
    ('', () => chats.delete(_temporary)),
    (
      " in the app's own menu",
      () => deleteConversation(runtime.container, _temporary),
    ),
    (
      ' by its id after the app left it',
      () async {
        runtime.container.read(activeConversationProvider.notifier).clear();
        await chats.delete(_temporary);
      },
    ),
  ]) {
    test('stays deleted when it is deleted meanwhile$how, and the copy the '
        'server made is in the list', () async {
    final (saving, made) = await savingAtServer();
    final gone = check(saving).throws<RpcError>(
      (it) => it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
    );
    await delete();
    check(open()).isNull();
    made.complete();
    await gone;
    check(moved).isEmpty();
    final list = runtime.container.read(conversationsProvider).requireValue;
    check(list.map((chat) => chat.id))
        .deepEquals([owui.chats.stored.keys.single]);
  });
  }

  test('saved while a delete of several is under way, it is left alone and '
      'told of', () async {
    owui.chats.seed('tide-log', userId: 'user-ada');
    final (saving, made) = await savingAtServer();
    final deletes = owui.chats.holdChatDeletes = Completer<void>();
    final deleting = chats.bulk(
      const BulkChats(
        chatIds: ['tide-log', _temporary],
        action: BulkChatAction.delete,
      ),
    );
    await owui.chats.chatDeleteAsked.future;
    made.complete();
    final saved = (await saving).chatId;
    deletes.complete();
    check((await deleting).failed).deepEquals([_temporary]);
    check(owui.chats.stored.keys).deepEquals([saved]);
    check(open()?.id).equals(saved);
  });
}
