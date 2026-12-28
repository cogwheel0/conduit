@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatSessionRegistryProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedToolIdsProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show userPermissionsProvider, userPermissionsRereadsProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// Continue Response, as Open WebUI's: the model keeps writing the chat's
/// last answer in that same message, which the server appends to and keeps
/// as one message.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;
  late EventBus events;

  const chatId = 'chat-glaze';

  /// Waiters for the end of a turn (`turn.completed` or `turn.failed`), by
  /// the answer's id: the milestone a test awaits.
  final ends = <String, List<Completer<String>>>{};

  /// While a test collects them, for each `chats.changed` naming the chat
  /// after its answer's turn has ended: its last message's words as stored
  /// then, read as the turns service reads the stored copy. Read for no other
  /// test: the read could meet the database closing after it.
  List<Future<String?>>? told;
  var turnEnded = false;

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('continue-response');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [settingsOnClock(StepClock())],
    );
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['kiln-model'];
    events = EventBus();
    ends.clear();
    told = null;
    turnEnded = false;
    events.attach('probe', (envelope) {
      if (envelope.event == ConduitEvents.turnCompleted ||
          envelope.event == ConduitEvents.turnFailed) {
        turnEnded = true;
      }
      if (turnEnded &&
          envelope.event == ConduitEvents.chatsChanged &&
          envelope.payload['chatId'] == chatId) {
        told?.add(
          readStoredConversation(
            runtime.container,
            chatId,
          ).then((stored) => stored?.messages.lastOrNull?.content),
        );
      }
      final id = envelope.payload['messageId'];
      if (id is! String) return;
      final ended = switch (envelope.event) {
        ConduitEvents.turnCompleted => 'completed',
        ConduitEvents.turnFailed => 'failed',
        _ => null,
      };
      if (ended == null) return;
      for (final waiter in ends.remove(id) ?? const <Completer<String>>[]) {
        waiter.complete(ended);
      }
    });
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(runtime.container, events: events, pause: (_) async {})
      ..turns = turns;
    addTearDown(chats.dispose);
  });

  Future<void> signIn({
    String email = 'ada@example.com',
    String password = 'pw-ada',
  }) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
    );
    final id = (await accounts.list()).activeAccountId!;
    final done = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !done.isCompleted) done.complete();
      },
      fireImmediately: true,
    );
    await done.future;
    watch.close();
  }

  /// A chat on the server with one question and its answer, pulled here.
  Future<Map<String, dynamic>> answeredChat({bool pull = true}) async {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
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
    if (pull) {
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
    }
    subscribeWindow(events, turns, 'probe', <String>[chatId]);
    return chat;
  }

  /// How the next turn of answer [id] ends: `completed` or `failed`.
  Future<String> ended(String id) {
    final waiter = Completer<String>();
    ends.putIfAbsent(id, () => <Completer<String>>[]).add(waiter);
    return waiter.future;
  }

  Future<ChatMessageDto> shownAnswer() async =>
      (await chats.get(chatId))!.messages.last;

  Map<String, dynamic> serverMessages() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  const ref = ContinueTurn(chatId: chatId, messageId: 'glaze-a');

  test('the answer goes on in the same message, kept as one', () async {
    await signIn();
    await answeredChat();
    owui.chats.answer = 'Then fire it.';
    check((await chats.get(chatId))!.abilities.continueResponse).isTrue();

    final end = ended('glaze-a');
    final accepted = await turns.continueAnswer(ref);
    check(await end).equals('completed');
    await turns.settled(chatId);

    check(accepted.assistantMessageId).equals('glaze-a');
    final shown = (await chats.get(chatId))!.messages;
    check([for (final m in shown) m.id]).deepEquals(['glaze-q', 'glaze-a']);
    check(shown.last.content).equals('A day. Then fire it.');
    check(serverMessages().keys).unorderedEquals(['glaze-q', 'glaze-a']);
    check((serverMessages()['glaze-a'] as Map)['content'])
        .equals('A day. Then fire it.');
  });

  test('the windows are told once the stored copy has the longer answer, '
      'not the copy from before it', () async {
    final delays = TurnsService.syncRetryDelays;
    TurnsService.syncRetryDelays = const <Duration>[Duration.zero];
    addTearDown(() => TurnsService.syncRetryDelays = delays);
    await signIn();
    await answeredChat();
    owui.chats
      ..answer = 'Then fire it.'
      ..saveContinuationLate = true;

    final reading = told = [];
    turnEnded = false;
    final end = ended('glaze-a');
    await turns.continueAnswer(ref);
    check(await end).equals('completed');
    await turns.settled(chatId);

    // Every telling after the turn ended, read at that moment, has the
    // longer answer: none went out with the copy from before it.
    told = null;
    final reads = await Future.wait(reading);
    check(reads).isNotEmpty();
    check(reads).every((it) => it.equals('A day. Then fire it.'));
  });

  test('Stop ends it where it got to, the earlier words kept', () async {
    await signIn();
    await answeredChat();
    owui.chats
      ..answer = 'Then fire it slowly.'
      ..holdStream = Completer<void>();

    final end = ended('glaze-a');
    await turns.continueAnswer(ref);
    await owui.chats.taskStarted.future;
    final first = turns.addressAnswers;
    check(first).length.equals(1);
    await turns.stop(chatId);
    await end;
    await turns.settled(chatId);

    check(owui.chats.stopped).isNotEmpty();
    final shown = (await chats.get(chatId))!.messages;
    check([for (final m in shown) m.id]).deepEquals(['glaze-q', 'glaze-a']);
    check(shown.last.content)
      ..startsWith('A day.')
      ..not((it) => it.equals('A day. Then fire it slowly.'));

    // Continued once more it is another reply, though the same message.
    owui.chats.holdStream = Completer<void>();
    await turns.continueAnswer(ref);
    check(turns.addressAnswers).length.equals(1);
    check(turns.addressAnswers.intersection(first)).isEmpty();
  });

  /// The model list read again from the server and held there, with no
  /// cached list to answer from first, so the continuation's model lookup
  /// waits on it; [FakeOwuiAuthServer.modelsAsked] says it got there.
  Future<Completer<void>> holdModelList() =>
      holdModelListAtServer(runtime, owui);

  /// Stops a continuation while [hold] holds one of its waits, which
  /// [asked] says it reached: nothing is sent, and the answer stays.
  Future<void> stopWhileHeld(
    Completer<void> hold,
    Future<void> asked, {
    bool answerOnly = false,
  }) async {
    final continuing = check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('stopped'),
    );
    await asked;
    // A Stop may wait for the dropped request to settle, so the wait it
    // holds is let go after it is asked. Stop This Response names the
    // answer (`turns.stop` with its id).
    final stopping = answerOnly
        ? turns
              .stopAnswer(chatId, ref.messageId)
              .then((stopped) => check(stopped).isTrue())
        : turns.stop(chatId);
    hold.complete();
    await stopping;
    await continuing;
    check(owui.chats.completions).isEmpty();
    final shown = await shownAnswer();
    check(shown.content).equals('A day.');
    check(shown.streaming).isFalse();
  }

  test('a Stop while it reads the settings keeps the request from going '
      'out', () async {
    await signIn();
    await answeredChat();
    final hold = owui.holdSettings = Completer<void>();
    await stopWhileHeld(hold, owui.settingsAsked.future);
  });

  test('a second continuation asked while one prepares is refused at once; '
      'a Stop then leaves the first sending nothing', () async {
    await signIn();
    await answeredChat();
    final hold = await holdModelList();

    final first = turns
        .continueAnswer(ref)
        .then<Object?>(
          (accepted) => accepted,
          onError: (Object error) => error,
        );
    await owui.modelsAsked.future;
    // Refused while the first still waits on the model list, before any Stop.
    await check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) => it
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.conflict)
        ..has((e) => e.args['reason'], 'reason').equals('generating'),
    );
    check(hold.isCompleted).isFalse();

    final stopping = turns.stop(chatId);
    hold.complete();
    await stopping;

    check(await first)
        .isA<RpcError>()
        .has((e) => e.args['reason'], 'reason')
        .equals('stopped');
    check(owui.chats.completions).isEmpty();
    check((await shownAnswer()).content).equals('A day.');
  });

  test("a Stop sent under the chat's new id while it prepares keeps the "
      'request from going out', () async {
    await signIn();
    await answeredChat();
    final hold = await holdModelList();
    final continuing = check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('stopped'),
    );
    await owui.modelsAsked.future;

    // The chat's id moves meanwhile, as a `local:` chat's does once stored.
    const movedId = 'chat-glaze-moved';
    final engine = runtime.container.read(syncEngineProvider.notifier);
    final remapped = engine.remapEvents.first;
    await engine.remapperForTesting!.remapChat(
      localId: chatId,
      serverId: movedId,
      serverCreatedAt: 1764000000,
      serverUpdatedAt: 1764000001,
    );
    await remapped;
    await pumpEventQueue();

    final stopping = turns.stop(movedId);
    hold.complete();
    await stopping;
    await continuing;
    check(owui.chats.completions).isEmpty();
  });

  test('a Stop naming the answer while it prepares leaves another turn in '
      'the chat running', () async {
    await signIn();
    await answeredChat();
    // The continuation waits on the account's permissions (its abilities);
    // a send reads none, so it starts in the chat meanwhile.
    final permissionsHold = owui.holdPermissions = Completer<void>();
    addTearDown(() {
      if (!permissionsHold.isCompleted) permissionsHold.complete();
    });
    runtime.container.invalidate(userPermissionsProvider);
    final continuing = check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('stopped'),
    );
    await owui.permissionsAsked.future;

    final firstWord = owui.chats.holdFirstWord = Completer<void>();
    addTearDown(() {
      if (!firstWord.isCompleted) firstWord.complete();
    });
    owui.chats.answer = 'Brush it on thin.';
    final other = await turns.send(
      const SendTurn(chatId: chatId, text: 'And how thick?'),
    );
    final otherEnded = ended(other.assistantMessageId);
    await owui.chats.taskStarted.future;

    check(await turns.stopAnswer(chatId, ref.messageId)).isTrue();
    permissionsHold.complete();
    await continuing;
    firstWord.complete();
    check(await otherEnded).equals('completed');
    check(owui.chats.completions).length.equals(1);
    check((await shownAnswer()).content).equals('Brush it on thin.');
  });

  test('a Stop naming the answer while it waits for the chat is told as '
      'stopped, though another turn runs there by then', () async {
    await signIn();
    // Its first wait is the continuation's, and lasts until the test says.
    final waits = Completer<void>();
    final goOn = Completer<void>();
    var now = DateTime(2026, 12, 27, 9);
    turns = TurnsService(
      runtime.container,
      events,
      now: () => now,
      pause: (wait) {
        if (!waits.isCompleted) {
          waits.complete();
          return goOn.future;
        }
        now = now.add(wait);
        return Future<void>(() {});
      },
    );
    addTearDown(turns.dispose);
    await answeredChat();
    final continuing = check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('stopped'),
    );
    await waits.future;

    final firstWord = owui.chats.holdFirstWord = Completer<void>();
    addTearDown(() {
      if (!firstWord.isCompleted) firstWord.complete();
    });
    owui.chats.answer = 'Brush it on thin.';
    final other = await turns.send(
      const SendTurn(chatId: chatId, text: 'And how thick?'),
    );
    final otherEnded = ended(other.assistantMessageId);
    await owui.chats.taskStarted.future;

    check(await turns.stopAnswer(chatId, ref.messageId)).isTrue();
    goOn.complete();
    await continuing;
    firstWord.complete();
    check(await otherEnded).equals('completed');
    check(owui.chats.completions).length.equals(1);
  });

  test('a Stop while it reads the model list keeps the request from going '
      'out', () async {
    await signIn();
    await answeredChat();
    final hold = await holdModelList();
    await stopWhileHeld(hold, owui.modelsAsked.future);
  });

  test('a Stop naming the answer while it prepares keeps the request from '
      'going out', () async {
    await signIn();
    await answeredChat();
    final hold = await holdModelList();
    await stopWhileHeld(hold, owui.modelsAsked.future, answerOnly: true);
  });

  test(
    'a refresh of the chat while the request is out does not cancel it',
    () async {
      await signIn();
      await answeredChat();
      owui.chats
        ..answer = 'Then fire it.'
        ..holdAdmission = Completer<void>();

      final end = ended('glaze-a');
      final continuing = turns.continueAnswer(ref);
      await owui.chats.admissionAsked.future;
      // The server's copy, still the finished answer, read while the request
      // waits: the answer here goes on regardless.
      final row = owui.chats.stored[chatId]!;
      (serverMessages()['glaze-q'] as Map)['content'] =
          'How long should the glaze dry, roughly?';
      row['updated_at'] = (row['updated_at'] as int) + 1;
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      owui.chats.holdAdmission!.complete();
      await continuing;
      check(await end).equals('completed');
      await turns.settled(chatId);

      check(owui.chats.stopped).isEmpty();
      final shown = (await chats.get(chatId))!.messages;
      check(shown.first.content)
          .equals('How long should the glaze dry, roughly?');
      check(shown.last.content).equals('A day. Then fire it.');
    },
  );

  test('a refused continuation leaves the answer as it was, to continue '
      'again', () async {
    await signIn();
    await answeredChat();
    owui.chats.refusal = <String, dynamic>{'detail': 'Synthetic refusal'};

    // Refused to the caller before its turn starts, or after: then its turn
    // fails. Either way the refusal reaches the window.
    final end = ended('glaze-a');
    var outcome = 'accepted';
    try {
      await turns.continueAnswer(ref);
    } on RpcError catch (error) {
      outcome = error.args['detail'] ?? error.code;
      check(error.args['failure']).equals('refused');
      check(error.args['words']).equals('Synthetic refusal');
    }
    if (outcome == 'accepted') outcome = await end;
    check(outcome).anyOf([
      (it) => it.contains('Synthetic refusal'),
      (it) => it.equals('failed'),
    ]);
    check(owui.chats.completions).length.equals(1);
    await turns.settled(chatId);

    final shown = await shownAnswer();
    check(shown.content).equals('A day.');
    check(shown.streaming).isFalse();
    check(shown.errorCode).isNull();
    check((serverMessages()['glaze-a'] as Map)['content']).equals('A day.');

    // The answer is finished again here, so it can be continued once the
    // server takes it.
    owui.chats
      ..refusal = null
      ..answer = 'Then fire it.';
    final again = ended('glaze-a');
    await turns.continueAnswer(ref);
    check(await again).equals('completed');
    await turns.settled(chatId);
    check((await shownAnswer()).content).equals('A day. Then fire it.');
  });

  test('with a tool server of the account\'s own picked and its settings '
      'unread, says why and leaves the answer', () async {
    owui.directConnections = true;
    owui.permissions = <String, dynamic>{
      'features': <String, dynamic>{'direct_tool_servers': true},
    };
    await signIn();
    await answeredChat();
    owui.chats.answer = 'Then fire it.';
    final end = ended('glaze-a');
    await turns.continueAnswer(ref);
    await end;
    await turns.settled(chatId);

    // The chat's own scope, open since.
    runtime.container
        .read(chatSessionRegistryProvider)
        .scopes
        .single
        .container
        .read(selectedToolIdsProvider.notifier)
        .set(const ['direct_server:weather']);
    owui.settingsBroken = true;
    await check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('settingsUnread'),
    );
    check(owui.chats.completions).length.equals(1);
    check((await shownAnswer()).content).equals('A day. Then fire it.');
  });

  test('only the last finished answer is continued', () async {
    await signIn();
    await answeredChat();

    await check(
      turns.continueAnswer(
        const ContinueTurn(chatId: chatId, messageId: 'glaze-q'),
      ),
    ).throws<RpcError>(
      (it) =>
          it.has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams),
    );
    check(owui.chats.completions).isEmpty();
  });

  test('an account without chat.continue_response is not offered it, '
      'and is refused it', () async {
    owui.permissions = <String, dynamic>{
      'chat': <String, dynamic>{'continue_response': false},
    };
    await signIn();
    await answeredChat();

    check((await chats.get(chatId))!.abilities.continueResponse).isFalse();
    await check(turns.continueAnswer(ref)).throws<RpcError>(
      (it) =>
          it.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    check(owui.chats.completions).isEmpty();
  });

  test('what is taken from the account while its chat is open leaves the '
      'chat, and the windows are told', () async {
    await signIn();
    await answeredChat();
    Future<(ChatAbilities, ChatMenuAbilities, List<String>)> offered() async {
      final chat = (await chats.get(chatId))!;
      return (
        chat.abilities,
        chat.summary.menu,
        [
          for (final action in chat.messages.last.answer!.footerActions)
            action.id,
        ],
      );
    }

    final (before, menu, actions) = await offered();
    check([
      before.editMessages,
      before.regenerate,
      before.readAloud,
      before.rate,
      before.deleteMessages,
      menu.delete,
      menu.share,
    ]).every((it) => it.isTrue());
    check(actions)
        .deepEquals(['copy', 'tts', 'regenerate', 'fork', 'share', 'delete']);

    final heard = Completer<void>();
    events.attach('list', (envelope) {
      if (envelope.event == ConduitEvents.chatsChanged &&
          envelope.payload['chatId'] == null &&
          !heard.isCompleted) {
        heard.complete();
      }
    });
    owui.permissions = <String, dynamic>{
      'chat': <String, dynamic>{
        for (final permission in const [
          'edit',
          'regenerate_response',
          'tts',
          'rate_response',
          'delete_message',
          'delete',
          'share',
        ])
          permission: false,
      },
    };
    await runtime.container.read(userPermissionsRereadsProvider).changed();
    await heard.future;

    final (after, menuAfter, actionsAfter) = await offered();
    check([
      after.editMessages,
      after.regenerate,
      after.readAloud,
      after.rate,
      after.deleteMessages,
      menuAfter.delete,
      menuAfter.share,
    ]).every((it) => it.isFalse());
    check(actionsAfter).deepEquals(['copy', 'fork', 'share']);
  });
}
