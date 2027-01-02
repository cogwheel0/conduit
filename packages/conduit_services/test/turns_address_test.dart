@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatSessionRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart' show ApiService;
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/account_scope.dart'
    show accountSwitchCountProvider;
import 'package:test/test.dart';

import 'support/connected.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/core.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// The answers an address change waits for or stops: the Open WebUI ones,
/// which arrive through the active account's address.
void main() {
  final openWebUi = ChatCompletionTransport.taskSocket.name;
  final answers =
      <
        ({
          String name,
          bool running,
          bool sending,
          Object? transport,
          bool counts,
        })
      >[
        (
          name: 'a running Open WebUI answer',
          running: true,
          sending: false,
          transport: openWebUi,
          counts: true,
        ),
        (
          name: 'an Open WebUI send admitted, its answer not yet there',
          running: false,
          sending: true,
          transport: null,
          counts: true,
        ),
        (
          name: 'a running LibreChat answer',
          running: true,
          sending: false,
          transport: kLibreChatTransport,
          counts: false,
        ),
        (
          name: 'a running direct answer',
          running: true,
          sending: false,
          transport: kDirectTransport,
          counts: false,
        ),
      ];
  for (final answer in answers) {
    test('${answer.name} ${answer.counts ? 'counts' : 'does not count'}', () {
      expect(
        answersThroughAddress(
          running: answer.running,
          sending: answer.sending,
          transport: answer.transport,
        ),
        answer.counts,
      );
    });
  }

  test('a LibreChat regenerate not yet started does not count: its send '
      'names no answer, and the one streaming at the end is LibreChat\'s', () {
    final asked = ChatMessage(
      id: 'question',
      role: 'user',
      content: 'Name a kitchen tool.',
      timestamp: DateTime.utc(2026, 11, 20),
    );
    final before = ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: 'A whisk.',
      timestamp: DateTime.utc(2026, 11, 20),
      metadata: const {'transport': kLibreChatTransport},
    );
    // The regenerate streams into the answer it replaces.
    final again = before.copyWith(content: '', isStreaming: true);
    final answer = sentAnswerAtTail(
      [asked, again],
      before: {before.id: before},
      settled: false,
    );
    expect(answer?.id, 'answer');
    expect(
      answersThroughAddress(
        running: false,
        sending: true,
        transport: answer?.metadata?['transport'],
      ),
      isFalse,
    );
  });

  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late AccountsService accounts;
  late String openWebUiAccount;
  late TurnsService turns;
  late StepClock clock;

  /// A fake Open WebUI reporting [version], signed in to with its user
  /// bound, and the turns service on a clock of the test's own.
  Future<void> signIn({
    String version = '0.13.1',
    bool socket = true,
  }) async {
    final temporary = Directory.systemTemp.createTempSync('turns-address');
    addTearDown(() => temporary.deleteSync(recursive: true));
    clock = StepClock();
    runtime = await startTestCore(
      temporary,
      overrides: [
        settingsOnClock(clock),
        if (!socket) socketServiceProvider.overrideWithValue(null),
      ],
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
          ..models = const ['kettle-model']
          ..version = version;
    addTearDown(owui.close);
    events = EventBus();
    accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final accountId = openWebUiAccount = added.accounts.activeAccountId!;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await runtime.container.read(activeServerProvider.future);
    // Chats already on the server are opened as the account's once its user
    // is bound. Certification starts that bind right after it is announced,
    // queued on storage's lock: a registry read made after the
    // announcement's own work (a microtask) is queued behind it.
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
    if (socket) await runtime.container.connected();
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
    );
    addTearDown(turns.dispose);
  }

  /// A send into a chat already on the server, held at a read of the account's
  /// settings: as it is admitted, or [atOutbox], as that prepares the request
  /// after the chat's update has gone out.
  Future<Future<SendTurnAccepted>> heldPreparing({
    required bool atOutbox,
    String chatId = 'chat-kitchen',
  }) async {
    owui.chats.seed(chatId, userId: 'user-ada');
    // The outbox reads them only when that was refused as it was admitted.
    owui
      ..settingsAsked = Completer<void>()
      ..settingsRefused = atOutbox
          ? () => !'${owui.chats.stored[chatId]}'.contains('Milk?')
          : null
      ..holdSettings = Completer<void>();
    final held = turns.send(
      SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Milk?',
      ),
    )..ignore();
    await clock.during(owui.settingsAsked.future);
    expect(turns.addressAnswering, isTrue);
    return held;
  }

  group('a reply the server answers for only once it is written', () {
    setUp(() => signIn(socket: false));
    final awaited = <String, Completer<EventEnvelope>>{};

    /// Sent into a chat already there, and held by the server.
    Future<({Future<SendTurnAccepted> send, List<EventEnvelope> told})>
    sent() async {
      final told = <EventEnvelope>[];
      events.attach('window', (envelope) {
        told.add(envelope);
        awaited.remove(envelope.event)?.complete(envelope);
      });
      owui.chats
        ..seed('chat-kitchen', userId: 'user-ada')
        ..holdAdmission = Completer<void>();
      final send = turns.send(
        const SendTurn(
          chatId: 'chat-kitchen',
          model: 'kettle-model',
          text: 'Milk?',
        ),
      )..ignore();
      await clock.during(owui.chats.admissionAsked.future);
      return (send: send, told: told);
    }

    /// The next [event] the window is told.
    Future<EventEnvelope> ended(String event) =>
        (awaited[event] = Completer<EventEnvelope>()).future;

    void window(Duration length) {
      final before = ApiService.heldRefusalWindow;
      ApiService.heldRefusalWindow = length;
      addTearDown(() => ApiService.heldRefusalWindow = before);
    }

    Map<String, dynamic> answerThere() =>
        (((owui.chats.stored['chat-kitchen']!['chat'] as Map)['history']
                        as Map)['messages']
                    as Map)
                .values
                .lastWhere((m) => (m as Map)['role'] == 'assistant')
            as Map<String, dynamic>;

    test('counts as sent only once refused, in the time it has for that', () async {
      window(const Duration(hours: 1));
      final (:send, told: _) = await sent();
      var counted = false;
      send.then((_) => counted = true).ignore();
      await clock.during(pumpEventQueue());
      expect(counted, isFalse);
      owui.chats
        ..refusal = {'detail': 'The kettle is off.'}
        ..holdAdmission!.complete();
      final accepted = await clock.during(send);
      expect(turns.isRunning(accepted.chatId), isFalse);
    });

    test('counts as sent after that, and a later refusal ends the answer '
        'with its reason', () async {
      window(Duration.zero);
      final (:send, told: _) = await sent();
      final accepted = await clock.during(send);
      expect(owui.chats.holdAdmission!.isCompleted, isFalse);
      expect(turns.isRunning(accepted.chatId), isTrue);

      subscribeWindow(events, turns, 'window', [accepted.chatId]);
      final failed = ended(ConduitEvents.turnFailed);
      owui.chats
        ..refusal = {'detail': 'The kettle is off.'}
        ..holdAdmission!.complete();
      expect(
        '${(await clock.during(failed)).payload}',
        contains('The kettle is off.'),
      );
      expect(turns.isRunning(accepted.chatId), isFalse);
    });

    test('asked to go on later, counts by that request, not by its first', () async {
      window(Duration.zero);
      final (:send, told: _) = await sent();
      final accepted = await clock.during(send);
      subscribeWindow(events, turns, 'window', [accepted.chatId]);
      final done = ended(ConduitEvents.turnCompleted);
      owui.chats.holdAdmission!.complete();
      final answer = '${(await clock.during(done)).payload['messageId']}';
      await clock.during(turns.settled(accepted.chatId));

      // Refused before it goes out: there is no live connection.
      await expectLater(
        clock.during(
          turns.continueAnswer(
            ContinueTurn(chatId: accepted.chatId, messageId: answer),
          ),
        ),
        throwsA(isA<RpcError>()),
      );
    });

    test('stopped, says that the server goes on, and tells it nothing', () async {
      window(Duration.zero);
      final (:send, :told) = await sent();
      final accepted = await clock.during(send);
      subscribeWindow(events, turns, 'window', [accepted.chatId]);

      await clock.during(turns.stop(accepted.chatId));

      expect(turns.isRunning(accepted.chatId), isFalse);
      expect(owui.chats.stopped, isEmpty);
      expect(answerThere()['done'], isNot(true));
      final blocks = told.lastWhere((e) => e.event == ConduitEvents.turnBlocks);
      expect('${blocks.payload}', contains('heldReplyStillRunning'));
    });
  });

  group('against a fake Open WebUI', () {
    setUp(signIn);

    /// Two chats already on the server: one answering, held after its
    /// first word, and the other's send taken by the server with its reply
    /// held (as Open WebUI holds it until the whole reply is written, with
    /// no socket to send it on). Returns the answering chat's id and the
    /// held send.
    Future<({String answering, Future<SendTurnAccepted> held})>
    answeringAndHeld() async {
      final chats = owui.chats
        ..seed('chat-garden', userId: 'user-ada')
        ..seed('chat-kitchen', userId: 'user-ada')
        ..holdStream = Completer<void>();
      final answering = await clock.during(
        turns.send(
          const SendTurn(
            chatId: 'chat-garden',
            model: 'kettle-model',
            text: 'Water the beans',
          ),
        ),
      );
      expect(turns.isRunning(answering.chatId), isTrue);
      chats
        ..admissionAsked = Completer<void>()
        ..holdAdmission = Completer<void>();
      final held = turns.send(
        const SendTurn(
          chatId: 'chat-kitchen',
          model: 'kettle-model',
          text: 'Milk?',
        ),
      )..ignore();
      await clock.during(chats.admissionAsked.future);
      expect(turns.addressAnswering, isTrue);
      return (answering: answering.chatId, held: held);
    }

    test('an address change stops the answers through it while a send\'s '
        'reply is still held: the send is dropped, not waited out', () async {
      final (:answering, :held) = await answeringAndHeld();

      await clock.during(turns.stopAddressAnswers());

      expect(owui.chats.holdAdmission!.isCompleted, isFalse);
      expect(owui.chats.stopped, hasLength(1));
      expect(turns.isRunning(answering), isFalse);
      expect(turns.addressAnswering, isFalse);
      await clock.during(held.then((_) {}, onError: (_) {}));
      expect(turns.addressAnswering, isFalse);
    });

    test('a reply is the same one from its send to its end', () async {
      final held = await heldPreparing(atOutbox: false);
      final asked = turns.addressAnswers;
      expect(asked, hasLength(1));
      owui.chats.holdStream = Completer<void>();
      owui.holdSettings!.complete();
      final sent = await clock.during(held);
      expect(turns.isRunning(sent.chatId), isTrue);
      expect(turns.addressAnswers, asked);
    });

    test('a message is stored and sent on one read of the settings', () async {
      const chatId = 'chat-kitchen';
      owui.chats.seed(chatId, userId: 'user-ada');
      // None is answered once the message is stored.
      owui
        ..settingsAsked = Completer<void>()
        ..settingsPass =
            (() => !'${owui.chats.stored[chatId]}'.contains('Milk?'))
        ..holdSettings = Completer<void>();

      await clock.during(
        turns.send(
          const SendTurn(chatId: chatId, model: 'kettle-model', text: 'Milk?'),
        ),
      );

      expect(owui.chats.completions, hasLength(1));
      expect(owui.settingsAsked.isCompleted, isFalse);
    });

    for (final (atOutbox, where) in const [
      (false, 'while its admission reads settings'),
      (true, 'while the outbox prepares its request'),
    ]) {
      test('an address change that reaches a send $where keeps its request '
          'from going out, and does not wait for an answer', () async {
        owui.chats.refuseSockets();
        final held = await heldPreparing(atOutbox: atOutbox);
        owui.chats.holdStream = Completer<void>();

        final changing = turns.stopAddressAnswers();
        owui.holdSettings!.complete();
        await clock.during(changing);
        await clock.during(held.then((_) {}, onError: (_) {}));

        expect(owui.chats.completions, isEmpty);
        expect(turns.addressAnswering, isFalse);
      });
    }

    test('an address change leaves alone a reply another window starts in '
        'another chat while it waits', () async {
      final held = await heldPreparing(atOutbox: false);
      final changing = turns.stopAddressAnswers();

      // The other chat's admission and outbox read settings too: anew, once
      // the read the first may still wait on has had its time.
      owui.settingsPass = () => true;
      clock.advance(const Duration(seconds: 10));
      owui.chats
        ..seed('chat-garden', userId: 'user-ada')
        ..holdStream = Completer<void>();
      final other = await clock.during(
        turns.send(
          const SendTurn(
            chatId: 'chat-garden',
            model: 'kettle-model',
            text: 'Water the beans',
          ),
        ),
      );
      owui.holdSettings!.complete();
      await clock.during(changing);
      await clock.during(held.then((_) {}, onError: (_) {}));

      expect(turns.isRunning(other.chatId), isTrue);
      expect(owui.chats.stopped, isEmpty);
    });

    test('Stop on a send whose reply is held drops it then', () async {
      final (answering: _, :held) = await answeringAndHeld();
      const chatId = 'chat-kitchen';

      await clock.during(turns.stop(chatId));

      expect(owui.chats.holdAdmission!.isCompleted, isFalse);
      expect(turns.isRunning(chatId), isFalse);
      await clock.during(held.then((_) {}, onError: (_) {}));
    });

    // The account's client changes while an answer streams, and the next
    // read of the chat's transcript (a frame's) is what rebuilds it: the
    // chat closes once that read is done, not underneath it.
    test('a client change first seen by a read of a streaming chat closes '
        'the chat after the read', () async {
      owui.chats
        ..seed('chat-garden', userId: 'user-ada')
        ..holdStream = Completer<void>();
      final garden = await clock.during(
        turns.send(
          const SendTurn(
            chatId: 'chat-garden',
            model: 'kettle-model',
            text: 'Water the beans',
          ),
        ),
      );
      final scope = runtime.container
          .read(chatSessionRegistryProvider)
          .scopes
          .single;

      runtime.container.invalidate(apiServiceProvider);

      expect(() => scope.messages, returnsNormally);
      await pumpEventQueue();
      expect(scope.isDisposed, isTrue);
      expect(turns.isRunning(garden.chatId), isFalse);
    });

    // A temporary chat lives only in the daemon: closing its scope keeps
    // its transcript, which the core empties as it notices the new client.
    test('a client change keeps the transcript of a temporary chat it '
        'closes', () async {
      owui.chats.holdStream = Completer<void>();
      final picnic = await clock.during(
        turns.send(
          const SendTurn(
            model: 'kettle-model',
            text: 'Plan a picnic',
            temporary: true,
          ),
        ),
      );
      final scope = runtime.container
          .read(chatSessionRegistryProvider)
          .scopes
          .single;

      runtime.container.invalidate(apiServiceProvider);
      scope.messages;
      await pumpEventQueue();

      expect(scope.isDisposed, isTrue);
      expect(
        turns.temporary.transcript(picnic.chatId).map((m) => m.content),
        contains('Plan a picnic'),
      );
    });
  });

  group('against a fake Open WebUI, then a fake LibreChat', () {
    setUp(signIn);

    test('an address change stops an Open WebUI answer, and leaves a running '
        'LibreChat answer alone', () async {
      final chats = owui.chats
        ..seed('chat-garden', userId: 'user-ada')
        ..holdStream = Completer<void>();
      final garden = await clock.during(
        turns.send(
          const SendTurn(
            chatId: 'chat-garden',
            model: 'kettle-model',
            text: 'Water the beans',
          ),
        ),
      );
      expect(turns.addressAnswering, isTrue);
      // The send returns once the turn starts here; the server has a task
      // to stop only once it has taken the completion.
      await clock.during(chats.taskStarted.future);
      await clock.during(turns.stopAddressAnswers());
      expect(chats.stopped, hasLength(1));
      expect(turns.isRunning(garden.chatId), isFalse);

      // LibreChat takes charge of the chats; Open WebUI's account stays
      // active, parked, and its address can still change.
      final libreChat = await FakeLibreChatChat.start();
      addTearDown(libreChat.close);
      libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
      final signedIn = await clock.during(
        LibreChatService(
          runtime.container,
          events: events,
          accounts: accounts,
        ).signIn(
          LibreChatSignIn(
            url: libreChat.url,
            email: 'avery@example.com',
            password: 'pw-avery',
          ),
        ),
      );
      expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
      // Preferences are the process's, and the next test signs in to Open
      // WebUI as the account in charge.
      addTearDown(
        () => clock.during(
          accounts.switchTo(
            AccountRef(
              accountId: openWebUiAccount,
              force: true,
              askedOver: signedIn.accountId,
            ),
          ),
        ),
      );
      final catalog = await clock.during(
        readSettled(runtime.container, libreChatModelCatalogProvider.future),
      );
      expect(catalog.map((m) => m.id), contains(FakeLibreChatChat.model));

      final sending = turns.send(
        const SendTurn(
          model: FakeLibreChatChat.model,
          text: 'Plan a ridge walk',
        ),
      );
      await clock.during(Future.any([libreChat.streamOpened, sending]));
      libreChat
        ..created('question-ridge', 'Plan a ridge walk')
        ..text('answer-ridge', 'Start at the');
      final ridge = await clock.during(sending);
      expect(turns.isRunning(ridge.chatId), isTrue);
      expect(turns.addressAnswering, isFalse);

      await clock.during(turns.stopAddressAnswers());
      expect(turns.isRunning(ridge.chatId), isTrue);
      expect(libreChat.aborts, isEmpty);
    });

    /// A LibreChat reply paused on a tool call, its card put to a window
    /// ([seen] says, in order, which cards were put and settled).
    Future<
      ({
        UiRequestsService windows,
        TurnsService pausing,
        FakeLibreChatChat libreChat,
        LibreChatSignInResult signedIn,
        SendTurnAccepted turn,
        UiRequest card,
        Future<String> withdrawn,
        List<String> seen,
        Stream<UiRequest> cards,
      })
    >
    pausedTide() async {
      final windows = UiRequestsService(events);
      final pausing = TurnsService(
        runtime.container,
        events,
        uiRequests: windows,
        now: clock.now,
        pause: clock.pause,
      );
      addTearDown(pausing.dispose);
      final asked = Completer<UiRequest>();
      final withdrawn = Completer<String>();
      final seen = <String>[];
      final cards = StreamController<UiRequest>.broadcast();
      addTearDown(cards.close);
      events.attach('window-1', (envelope) {
        if (envelope.event == ConduitEvents.uiRequest) {
          final card = UiRequest.fromJson(envelope.payload);
          seen.add('put ${card.messageArgs['title']}');
          cards.add(card);
          if (!asked.isCompleted) asked.complete(card);
        }
        if (envelope.event == ConduitEvents.uiSettled) {
          seen.add('settled');
          if (!withdrawn.isCompleted) {
            withdrawn.complete('${envelope.payload['requestId']}');
          }
        }
      });
      addTearDown(() => events.detach('window-1'));
      events.subscribe(
        'window-1',
        const EventSubscription(
          events: [ConduitEvents.uiRequest, ConduitEvents.uiSettled],
        ),
      );

      final libreChat = await FakeLibreChatChat.start();
      addTearDown(libreChat.close);
      libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
      final signedIn = await clock.during(
        LibreChatService(
          runtime.container,
          events: events,
          accounts: accounts,
        ).signIn(
          LibreChatSignIn(
            url: libreChat.url,
            email: 'avery@example.com',
            password: 'pw-avery',
          ),
        ),
      );
      expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
      await clock.during(
        readSettled(runtime.container, libreChatModelCatalogProvider.future),
      );

      final sending = pausing.send(
        const SendTurn(model: FakeLibreChatChat.model, text: 'Check the tide'),
      );
      await clock.during(Future.any([libreChat.streamOpened, sending]));
      libreChat
        ..created('question-tide', 'Check the tide')
        ..text('answer-tide', 'Looking');
      final turn = await clock.during(sending);
      libreChat.paused({
        'actionId': 'act-tide',
        'conversationId': 'conv-ridge',
        'payload': {
          'type': 'tool_approval',
          'action_requests': [
            {
              'tool_call_id': 'call-tide',
              'name': 'lookup_tide',
              'arguments': {'harbour': 'Port Wren'},
            },
          ],
          'review_configs': [
            {
              'tool_call_id': 'call-tide',
              'allowed_decisions': ['approve', 'reject'],
            },
          ],
        },
      });
      final card = await clock.during(asked.future);
      expect(card.messageArgs['chatId'], turn.chatId);
      return (
        windows: windows,
        pausing: pausing,
        libreChat: libreChat,
        signedIn: signedIn,
        turn: turn,
        card: card,
        withdrawn: withdrawn.future,
        seen: seen,
        cards: cards.stream,
      );
    }

    test('a LibreChat pause belongs to the account it came under: a change '
        'of the account in charge takes its card back, and an answer given '
        'as it changes sends nothing', () async {
      final (
        :windows,
        :pausing,
        :libreChat,
        :signedIn,
        :turn,
        :card,
        :withdrawn,
        :seen,
        :cards,
      ) = await pausedTide();
      // A window answers in the instant the account changes, before the
      // reply it paused has heard of the change.
      final answerAtTheChange = runtime.container.listen<int>(
        accountSwitchCountProvider,
        (_, _) => windows.respond(
          UiResponse(requestId: card.requestId, choice: 'approve'),
        ),
      );
      addTearDown(answerAtTheChange.close);

      // Open WebUI takes charge of the chats again.
      await clock.during(
        accounts.switchTo(
          AccountRef(
            accountId: openWebUiAccount,
            force: true,
            askedOver: signedIn.accountId,
          ),
        ),
      );
      expect(await clock.during(withdrawn), card.requestId);
      // Not put to a window of the next account that connects now.
      expect(windows.pending, isEmpty);
      // An answer that comes later is taken by nothing.
      expect(
        windows.respond(
          UiResponse(requestId: card.requestId, choice: 'reject'),
        ),
        isFalse,
      );
      await clock.during(pumpEventQueue());
      expect(libreChat.resumes, isEmpty);
    });

    test('a LibreChat pause answered elsewhere takes its card back when the '
        'resumed stream no longer has it, or has another in its place, before '
        'the next pause is put, and when Stop is pressed', () async {
      final (
        :windows,
        :pausing,
        :libreChat,
        :signedIn,
        :turn,
        :card,
        :withdrawn,
        :seen,
        :cards,
      ) = await pausedTide();
      // Answered on another device while the stream was away: the resumed
      // stream's snapshot has no pause, and the reply goes on to the next.
      libreChat.resumed();
      final next = cards.first;
      libreChat.paused({
        'actionId': 'act-weather',
        'conversationId': 'conv-ridge',
        'payload': {
          'type': 'tool_approval',
          'action_requests': [
            {'tool_call_id': 'call-weather', 'name': 'lookup_weather'},
          ],
          'review_configs': [
            {
              'tool_call_id': 'call-weather',
              'allowed_decisions': ['approve', 'reject'],
            },
          ],
        },
      });
      await clock.during(next);
      expect(seen, ['put lookup_tide', 'settled', 'put lookup_weather']);
      expect(await clock.during(withdrawn), card.requestId);
      expect(windows.pending.map((r) => r.messageArgs['title']), [
        'lookup_weather',
      ]);

      // Replaced outright: the resumed stream's snapshot carries the next
      // pause where this one was. Its card is settled before the next is
      // put.
      final third = cards.first;
      libreChat.resumed(
        pause: {
          'actionId': 'act-wind',
          'conversationId': 'conv-ridge',
          'payload': {
            'type': 'tool_approval',
            'action_requests': [
              {'tool_call_id': 'call-wind', 'name': 'lookup_wind'},
            ],
            'review_configs': [
              {
                'tool_call_id': 'call-wind',
                'allowed_decisions': ['approve', 'reject'],
              },
            ],
          },
        },
      );
      await clock.during(third);
      expect(seen, [
        'put lookup_tide',
        'settled',
        'put lookup_weather',
        'settled',
        'put lookup_wind',
      ]);
      expect(windows.pending.map((r) => r.messageArgs['title']), [
        'lookup_wind',
      ]);

      // Stop pressed while the server still holds the run (its abort
      // held): the card goes at the press, and an answer given then is
      // taken by nothing.
      final wind = windows.pending.single;
      libreChat.abortHold = Completer<void>();
      final stopping = pausing.stop(turn.chatId);
      expect(seen.last, 'settled', reason: 'the card outlived the Stop');
      expect(
        windows.respond(
          UiResponse(requestId: wind.requestId, choice: 'approve'),
        ),
        isFalse,
      );
      await clock.during(libreChat.abortAsked.future);
      libreChat.abortHold!.complete();
      await clock.during(stopping);
      expect(libreChat.resumes, isEmpty);
    });
  });

  // 0.13.4 passes both on to the provider instead of reading them. The core
  // tests cover each version; this one shows conduitd's client reads it.
  group('against a fake Open WebUI 0.13.4', () {
    setUp(() => signIn(version: '0.13.4'));

    test('a send leaves out model_item and tool_servers', () async {
      owui.chats.seed('chat-kitchen', userId: 'user-ada');

      await clock.during(
        turns.send(
          const SendTurn(
            chatId: 'chat-kitchen',
            model: 'kettle-model',
            text: 'Milk?',
          ),
        ),
      );
      await clock.during(owui.chats.admissionAsked.future);

      final asked = owui.chats.completions.single;
      expect(asked.containsKey('model_item'), isFalse);
      expect(asked.containsKey('tool_servers'), isFalse);
    });
  });

  group('against a fake Open WebUI before 0.9', () {
    setUp(() => signIn(version: '0.8.5'));

    for (final (step, reads) in const [('read', true), ('saved', false)]) {
      test('a Stop while its pending turn is $step, which then loses its '
          'connection, keeps the request from going out on any later '
          'attempt, and its answer ends stopped', () async {
        const chatId = 'chat-kitchen';
        final chats = owui.chats;
        final held = await heldPreparing(atOutbox: true);
        chats.dropHeldChats = true;
        if (reads) {
          chats
            ..chatReadAsked = Completer<void>()
            ..holdChatReads = Completer<void>();
        } else {
          chats
            ..chatSaveAsked = Completer<void>()
            ..holdChatSaves = Completer<void>();
        }
        owui.holdSettings!.complete();
        await clock.during(
          (reads ? chats.chatReadAsked : chats.chatSaveAsked).future,
        );

        final stopping = turns.stop(chatId);
        await pumpEventQueue();
        (reads ? chats.holdChatReads : chats.holdChatSaves)!.complete();
        await clock.during(stopping);
        await clock.during(held.then((_) {}, onError: (_) {}));

        expect(chats.completions, isEmpty);
        final db = runtime.container.read(appDatabaseProvider)!;
        final ops = await db.select(db.outboxOps).get();
        expect([
          for (final op in ops)
            if (op.chatId == chatId) op.kind,
        ], isNot(contains('requestCompletion')));
        final answers = [
          for (final row in await db.messagesDao.getForChat(chatId))
            if (row.role == 'assistant')
              jsonDecode(row.payload) as Map<String, dynamic>,
        ];
        expect(answers, isNotEmpty);
        expect(answers.last['isStreaming'], isFalse);
      });
    }
  });
}
