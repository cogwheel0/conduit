@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/scaffolding.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// A chat's delete shows in the windows at once, and its server may refuse it
/// after that: the chat is then one like any other again, in a window that
/// still shows it too.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late ChatsService chats;
  late StepClock clock;

  const chatId = 'chat-glaze';

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('delete-refused');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      outboxDrainGate: drainsInTurn(() => runtime),
    );
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          )
          ..models = const ['kiln-model'];
    addTearDown(owui.close);
    events = EventBus();
    runtime.window.chatRefusals.attach(
      events,
      inCharge: () => runtime.container.read(chatRefusalOwnerProvider),
    );
    addTearDown(runtime.window.chatRefusals.detach);
    clock = StepClock();
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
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
    chats = ChatsService(runtime.container, events: events, pause: (_) async {})
      ..turns = turns;
    addTearDown(chats.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    final accountId = added.accounts.activeAccountId!;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    // As in turns_elsewhere_test.dart: a chat on the server is the account's
    // once its user is bound.
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final bound = Completer<void>();
    final watch = runtime.container.listen<Object?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, _) => Future<void>.microtask(() async {
        final registry = await storage.getOpenWebUiRegistryStrict();
        if (registry.account(accountId)?.userId != null && !bound.isCompleted) {
          bound.complete();
        }
      }),
      fireImmediately: true,
    );
    addTearDown(watch.close);
    await bound.future;
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(const core.Model(id: 'kiln-model', name: 'kiln-model'));
  });

  Future<void> storeAnsweredChat() async {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
    (owui.chats.stored[chatId]!['chat'] as Map)['history'] = <String, dynamic>{
      'currentId': 'glaze-a',
      'messages': <String, dynamic>{
        'glaze-q': <String, dynamic>{
          'id': 'glaze-q',
          'parentId': null,
          'childrenIds': <String>['glaze-a'],
          'role': 'user',
          'content': 'How long should the glaze dry?',
          'timestamp': 1764000000,
        },
        'glaze-a': <String, dynamic>{
          'id': 'glaze-a',
          'parentId': 'glaze-q',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'A day.',
          'model': 'kiln-model',
          'done': true,
          'timestamp': 1764000001,
        },
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

  Iterable<ChatSummary> listed(ChatList list) =>
      list.chats.where((chat) => chat.id == chatId);

  Future<List<String>?> read() async =>
      (await chats.get(chatId))?.messages.map((m) => m.content).toList();

  test('a chat whose delete its server refuses is listed and read again, and '
      'takes a new name, a message and another delete', () async {
    await storeAnsweredChat();
    const words = ['How long should the glaze dry?', 'A day.'];
    check(await read()).isNotNull().deepEquals(words);
    events.attach('window', (_) {});
    subscribeWindow(events, turns, 'window', <String>[chatId]);

    owui.chats.refusedChatDeletes.add(chatId);
    final answer = owui.chats.holdChatDeletes = Completer<void>();
    check(listed(await chats.delete(chatId))).isEmpty();
    await owui.chats.chatDeleteAsked.future;
    // Gone in a window that shows it too, before the server has answered.
    check(await read()).isNull();
    check(listed(await chats.list())).isEmpty();

    final refused = Completer<ChatChangeRefused>();
    // What has a window that shows the chat read it again, once the list has it.
    final told = Completer<void>();
    bool isBack() => (runtime.container.read(conversationsProvider).value ?? [])
        .any((chat) => chat.id == chatId);
    addTearDown(
      events.tap((event, _, payload) {
        if (event == ConduitEvents.chatsChangeRefused) {
          refused.complete(ChatChangeRefused.fromJson(payload));
          // The list can be told of for something else just before that.
          events.emit(ConduitEventSpecs.chatsChanged, const ChatsChanged());
        }
        if (event != ConduitEvents.chatsChanged || !isBack()) return;
        final of = ChatsChanged.fromJson(payload).chatId;
        if ((of == null || of == chatId) && !told.isCompleted) told.complete();
      }),
    );
    answer.complete();
    check(await refused.future).equals(
      const ChatChangeRefused(
        refusal: ChatRefusalKind.deleted,
        title: 'Glaze test',
      ),
    );
    await told.future;
    check(listed(await chats.list()).single.title).equals('Glaze test');
    check(await read()).isNotNull().deepEquals(words);

    owui.chats.refusedChatDeletes.clear();
    final renamed = await chats.rename(chatId, 'Glaze, dried');
    check(listed(renamed).single.title).equals('Glaze, dried');
    await owui.chats.storedAs(
      () => owui.chats.stored[chatId]?['title'] == 'Glaze, dried',
    );

    final sent = await clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'kiln-model',
          text: 'And in the rain?',
        ),
      ),
    );
    check(sent.chatId).equals(chatId);
    check(await read())
        .isNotNull()
        .containsEqualInOrder([...words, 'And in the rain?']);

    check(listed(await chats.delete(chatId))).isEmpty();
    await owui.chats.storedAs(() => !owui.chats.stored.containsKey(chatId));
    check(listed(await chats.list())).isEmpty();
  });
}
