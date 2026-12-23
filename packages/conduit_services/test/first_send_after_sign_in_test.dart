@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show
        appDatabaseProvider,
        databaseManagerProvider,
        openWebUiDatabasePurgeProvider;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSendNotSent, chatMessagesProvider, durableSend, startNewChat;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A sign-in clears what another account may have left before it opens the
/// account's store. The models can be there first, and a message sent then.
void main() {
  late CoreRuntime runtime;
  late ProviderContainer app;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late AuthService auth;
  late Completer<void> cleared;
  late Future<void> clearing;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('first-send');
    addTearDown(() => temporary.deleteSync(recursive: true));
    cleared = Completer<void>();
    final began = Completer<void>();
    clearing = began.future;
    runtime = await startTestCore(
      temporary,
      overrides: [
        openWebUiDatabasePurgeProvider.overrideWith(
          (ref) => (serverId) async {
            if (!began.isCompleted) began.complete();
            await cleared.future;
            await ref.read(databaseManagerProvider).deleteFor(serverId);
          },
        ),
      ],
    );
    addTearDown(runtime.dispose);
    addTearDown(() {
      if (!cleared.isCompleted) cleared.complete();
    });
    app = runtime.container;
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
              'bo@example.com': (id: 'user-bo', name: 'Bo', password: 'pw-bo'),
            },
          )
          ..models = const ['gpt-5'];
    addTearDown(owui.close);
    final events = EventBus();
    final accounts = AccountsService(app, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(app);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await app.read(activeServerProvider.future);
    holdAppChat(runtime);
    app.listen(syncTriggersProvider, (_, _) {});
    final services = ProtocolServices(
      events: events,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'ios',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(
        window: await WindowPorts.open(),
        sharesAppContainer: true,
      ),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    services.attach(app);
    turns = services.turns;
    app
        .read(selectedModelProvider.notifier)
        .set((await app.read(modelsProvider.future)).single);
    await clearing;
  });

  Future<SendTurnAccepted> send() {
    expect(app.read(appDatabaseProvider), isNull);
    final sent = turns.send(
      const SendTurn(text: 'Herons?', model: 'gpt-5', openChat: true),
    );
    sent.ignore();
    return sent;
  }

  test('a message waits for the account\'s store, and goes to one chat '
      'there', () async {
    final asked = owui.chats.admissionAsked = Completer<void>();
    final sent = send();
    await pumpEventQueue();
    expect(asked.isCompleted, isFalse);

    cleared.complete();
    final accepted = await sent;
    await asked.future.timeout(const Duration(seconds: 8));

    final open = app.read(activeConversationProvider)!;
    expect(
      open.messages.map((m) => m.id),
      contains(accepted.assistantMessageId),
    );
    expect(owui.chats.stored.keys, [open.id]);
    expect(owui.chats.completions, hasLength(1));
  });

  // Until the account is certified, a chat of its is cleared as one that may be
  // another account's.
  test('a temporary one waits too, and is stored nowhere', () async {
    final asked = owui.chats.admissionAsked = Completer<void>();
    final sent = turns.send(
      const SendTurn(text: 'Herons?', model: 'gpt-5', temporary: true),
    );
    sent.ignore();
    await pumpEventQueue();
    cleared.complete();
    await sent;
    await asked.future.timeout(const Duration(seconds: 8));
    expect(owui.chats.stored, isEmpty);
  });

  test('one that names no model goes nowhere once another is picked', () async {
    expect(app.read(appDatabaseProvider), isNull);
    final sent = turns.send(const SendTurn(text: 'Herons?', openChat: true));
    sent.ignore();
    await pumpEventQueue();
    app
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'gpt-6', name: 'gpt-6'));
    cleared.complete();

    await expectLater(sent, throwsA(isA<RpcError>()));
    expect(owui.chats.completions, isEmpty);
  });

  // `closed`, as wherever the app has another chat open: what sent it lets go
  // of the message's row with the chat.
  test('a message goes nowhere once the app opens another chat', () async {
    final sent = send();
    await pumpEventQueue();
    app
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            Conversation(
              id: 'local:chat-egret',
              title: 'Egrets',
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
            ChatStorageKind.directLocal,
          ),
        );
    cleared.complete();

    await expectLater(
      sent,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'closed'),
      ),
    );
    expect(owui.chats.completions, isEmpty);
  });

  // Two empty drafts of one folder and model differ in nothing else.
  test('a message goes nowhere once New Chat is pressed', () async {
    final sent = send();
    await pumpEventQueue();
    startNewChat(app, modelForNewConversation: app.read(selectedModelProvider));
    await pumpEventQueue();
    expect(app.read(selectedModelProvider)?.id, 'gpt-5');
    cleared.complete();

    // Not `closed`: the native page then gives the words back.
    await expectLater(
      sent,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'changed'),
      ),
    );
    expect(app.read(chatMessagesProvider), isEmpty);
    expect(owui.chats.stored, isEmpty);
    expect(owui.chats.completions, isEmpty);
  });

  // Flutter's own send takes the notes and pages from the tray after the wait.
  test('the app\'s own send takes nothing attached while it waits', () async {
    void attach() => app
        .read(contextAttachmentsProvider.notifier)
        .addWeb(displayName: 'Tides', content: 'Ebb at six.', url: '');
    attach();
    final sent = durableSend(app, 'Herons?', null);
    sent.ignore();
    await pumpEventQueue();
    attach();
    cleared.complete();

    await expectLater(sent, throwsA(isA<ChatSendNotSent>()));
    expect(app.read(contextAttachmentsProvider), hasLength(2));
    expect(app.read(chatMessagesProvider), isEmpty);
    expect(owui.chats.completions, isEmpty);
  });

  test('a message goes nowhere once another account has signed in', () async {
    final sent = send();
    await pumpEventQueue();
    await auth.loginWithPassword(
      const PasswordLogin(username: 'bo@example.com', password: 'pw-bo'),
    );
    cleared.complete();

    await expectLater(
      sent,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
            .having((e) => e.args['reason'], 'reason', 'account'),
      ),
    );
    expect(owui.chats.stored, isEmpty);
    expect(owui.chats.completions, isEmpty);
  });
}
