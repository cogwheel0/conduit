@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatStreamClientProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatSyncEngineProvider;
import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show loadConversationProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/window.dart';

/// Has a database's read of [chatId] wait for what it is given. Others, such as
/// the chat list's, come at any time.
final class _HeldRead extends QueryInterceptor {
  _HeldRead(this.chatId, this.next);

  final String chatId;

  final Completer<void>? Function() next;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (args.contains(chatId)) await next()?.future;
    return super.runSelect(executor, statement, args);
  }
}

/// A LibreChat answer that its server is still writing as `conduitd` starts: the
/// app was quit in the middle of it. The window shows the half the server saved.
void main() {
  const chatId = 'conv-tide';
  late CoreRuntime runtime;
  late FakeLibreChatChat libreChat;
  late EventBus events;
  late TurnsService turns;
  late List<EventEnvelope> window;

  /// What the server says of the chat's answer when it is asked, in turn; the
  /// last one from then on.
  late List<Map<String, Object?>> says;
  late int asked;

  /// Holds the next read of the chat from the database, where there is one.
  Completer<void>? chatRead;

  /// Completes as that read begins.
  var readOut = Completer<void>();

  Map<String, dynamic> message(String id, String text, {bool half = false}) => {
    'messageId': id,
    'parentMessageId': id == 'question'
        ? '00000000-0000-0000-0000-000000000000'
        : 'question',
    'isCreatedByUser': id == 'question',
    'text': id == 'question' ? text : '',
    if (id != 'question')
      'content': [
        {'type': 'text', 'text': text},
      ],
    'unfinished': half,
    'createdAt': '2026-12-01T10:00:0${id == 'question' ? 0 : 5}.000Z',
  };

  void stored(String answer, {bool half = false}) =>
      libreChat.fake.addConversation(
        chatId,
        title: 'Tides',
        updatedAt: DateTime.utc(2026, 12, 1, 10, half ? 1 : 2),
        messageList: [
          message('question', 'When is low tide?'),
          message('answer', answer, half: half),
        ],
      );

  Future<void> signIn([FakeLibreChatChat? at, String user = 'avery']) async {
    final events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    final signedIn =
        await LibreChatService(
          runtime.container,
          events: events,
          accounts: accounts,
        ).signIn(
          LibreChatSignIn(
            url: (at ?? libreChat).url,
            email: '$user@example.com',
            password: 'pw-$user',
          ),
        );
    expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
    accounts.dispose();
  }

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('librechat-restart');
    addTearDown(() => temporary.deleteSync(recursive: true));
    libreChat = await FakeLibreChatChat.start();
    addTearDown(libreChat.close);
    libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    asked = 0;
    says = [
      {'active': true, 'createdAt': 42},
    ];
    libreChat.fake.on('GET', '/api/agents/chat/status/$chatId', (_, _) {
      final answer = says[asked < says.length ? asked : says.length - 1];
      asked++;
      return FakeLibreChatResponse.json(answer);
    });
    stored('At noon', half: true);
    final preferences = InMemoryKeyValueStore();
    final secrets = InMemorySecureKeyValueStore();
    chatRead = null;
    Future<CoreRuntime> start() => startTestCore(
      temporary,
      interceptDatabase: (file) =>
          file.startsWith('librechat_') ? _HeldRead(chatId, () {
            final held = chatRead;
            chatRead = null;
            if (held != null) readOut.complete();
            return held;
          }) : null,
      preferences: preferences,
      secureStore: secrets,
    );
    // Quit with the half on this computer, and started again.
    runtime = await start();
    await signIn();
    await runtime.container.read(libreChatSyncEngineProvider)!.pullChat(chatId);
    await runtime.dispose();
    runtime = await start();
    addTearDown(runtime.dispose);
    events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    final delays = TurnsService.syncRetryDelays;
    TurnsService.syncRetryDelays = List.filled(
      400,
      const Duration(milliseconds: 5),
    );
    addTearDown(() => TurnsService.syncRetryDelays = delays);
    window = <EventEnvelope>[];
    events.attach('window', window.add);
  });

  /// The account is signed in again, with what it had.
  Future<void> signedInAgain() async {
    final done = Completer<void>();
    final watch = runtime.container.listen(libreChatStreamClientProvider, (
      _,
      streams,
    ) {
      if (streams != null && !done.isCompleted) done.complete();
    }, fireImmediately: true);
    await done.future;
    watch.close();
  }

  Future<void> until(bool Function() ok) {
    if (ok()) return Future<void>.value();
    final done = Completer<void>();
    late final void Function() untap;
    untap = events.tap(
      // The window has the event once this one is through.
      (_, _, _) => scheduleMicrotask(() {
        if (done.isCompleted || !ok()) return;
        done.complete();
        untap();
      }),
    );
    return done.future;
  }

  Iterable<EventEnvelope> heard(String event) =>
      window.where((e) => e.event == event);

  Future<List<String>> answers() async => [
    for (final m in (await runtime.container.refresh(
      loadConversationProvider(chatId).future,
    )).messages)
      if (m.role == 'assistant') m.content,
  ];

  void show() => subscribeWindow(events, turns, 'window', [chatId]);

  for (final open in [false, true]) {
    test('an answer still being written is a turn in '
        '${open ? 'the chat that was open' : 'a chat opened from the list'}',
        () async {
      // The chat that was open is shown before the account has signed in.
      if (open) {
        expect(runtime.container.read(libreChatStreamClientProvider), isNull);
        show();
      } else {
        await signedInAgain();
        expect(await answers(), ['At noon']);
        show();
      }
      await libreChat.streamOpened;
      libreChat
        ..pickedUp('answer', 'At noon')
        ..text('answer', ' and at');
      await until(
        () => heard(ConduitEvents.turnDelta)
            .any((e) => '${e.payload['text']}'.contains('and at')),
      );
      expect(
        heard(ConduitEvents.turnStarted).single.payload['messageId'],
        'answer',
      );
      expect(turns.isRunning(chatId), isTrue);

      stored('At noon and at midnight.');
      libreChat.finished('answer', 'At noon and at midnight.');
      await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      expect(
        heard(ConduitEvents.turnCompleted).single.payload['text'],
        'At noon and at midnight.',
      );
      expect(heard(ConduitEvents.turnStarted), hasLength(1));
      expect(libreChat.aborts, isEmpty);
      await until(() => heard(ConduitEvents.chatsChanged).isNotEmpty);
      expect(await answers(), ['At noon and at midnight.']);
    });
  }

  test('Stop stops it on its server', () async {
    await signedInAgain();
    show();
    await libreChat.streamOpened;
    libreChat
      ..pickedUp('answer', 'At noon')
      ..text('answer', ' and at');
    await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);
    await turns.stop(chatId);
    await libreChat.abortAsked.future;
    expect((libreChat.aborts.single! as Map)['generationCreatedAt'], 42);
  });

  /// The window follows the answer and has seen it grow.
  Future<void> followed() async {
    await signedInAgain();
    show();
    await libreChat.streamOpened;
    libreChat
      ..pickedUp('answer', 'At noon')
      ..text('answer', ' and at');
    await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);
  }

  test('the window reads the chat again once the end is stored, which can be '
      'later', () async {
    await followed();
    var reads = 0;
    libreChat.fake.beforeAnswer = (request) async {
      if (request.path.startsWith('/api/messages/') && ++reads == 4) {
        stored('At noon and at midnight.');
      }
    };
    libreChat.finished('answer', 'At noon and at midnight.');
    await until(() => heard(ConduitEvents.chatsChanged).isNotEmpty);
    expect(await answers(), ['At noon and at midnight.']);
  });

  test('a new chat whose first reads fail after its answer is read again, and '
      'then the window is told', () async {
    await signedInAgain();
    await runtime.container.read(libreChatModelCatalogProvider.future);
    final sending = turns.send(
      const SendTurn(
        model: FakeLibreChatChat.model,
        text: 'Which ridge is dry?',
      ),
    );
    await libreChat.streamOpened;
    libreChat
      ..created('asked', 'Which ridge is dry?')
      ..text('ridge', 'The north');
    final sent = await sending;
    subscribeWindow(events, turns, 'window', [sent.chatId]);
    libreChat.fake.addConversation(
      sent.chatId,
      title: 'Ridges',
      messageList: [
        {...message('question', 'Which ridge is dry?'), 'messageId': 'asked'},
        {...message('ridge', 'The north one.'), 'parentMessageId': 'asked'},
      ],
    );
    var reads = 0;
    libreChat.fake.on('GET', '/api/messages/${sent.chatId}', (_, match) {
      if (++reads <= 8) return FakeLibreChatResponse.json({}, statusCode: 500);
      return FakeLibreChatResponse.json(libreChat.fake.messages[sent.chatId]);
    });
    bool told(EventEnvelope e) =>
        e.event == ConduitEvents.chatsChanged &&
        e.payload['chatId'] == sent.chatId;
    final before = window.where(told).length;
    libreChat.finished('ridge', 'The north one.');
    await until(() => window.where(told).length > before);

    final kept = await readStoredConversation(runtime.container, sent.chatId);
    expect(kept?.messages.map((m) => m.content), [
      'Which ridge is dry?',
      'The north one.',
    ]);
  });

  test('one that another device stopped is not waited for', () async {
    await followed();
    TurnsService.syncRetryDelays = const [Duration(hours: 1)];
    libreChat.finished('answer', 'At noon', aborted: true);
    await until(() => heard(ConduitEvents.chatsChanged).isNotEmpty);
    expect(await answers(), ['At noon']);
  });

  test('an account left while its chat is read hands nothing of it to the '
      'next', () async {
    await signedInAgain();
    final next = await FakeLibreChatChat.start();
    addTearDown(next.close);
    next.fake.addUser(email: 'blake@example.com', password: 'pw-blake');
    readOut = Completer<void>();
    final held = chatRead = Completer<void>();
    show();
    await readOut.future;
    await signIn(next, 'blake');
    held.complete();
    // Time for what would go out: the same way, there and back.
    for (var i = 0; i < 40; i++) {
      await runtime.container
          .read(libreChatSyncEngineProvider)!
          .pullChat('nobodys');
    }
    expect(
      next.fake.requests.map((r) => r.path).where((p) => p.contains(chatId)),
      isEmpty,
    );
  });

  test('one that ended since the chat was read is there whole, once', () async {
    await signedInAgain();
    says = [
      {'active': false},
    ];
    // The end is stored by the time the status is asked for.
    stored('At noon and at midnight.');
    show();
    await until(
      () => heard(ConduitEvents.chatsChanged)
          .any((e) => e.payload['chatId'] == chatId),
    );
    expect(await answers(), ['At noon and at midnight.']);
    expect(heard(ConduitEvents.turnStarted), isEmpty);
    expect(asked, 1);
  });

  test('one that ends as it is about to be followed is there whole, once',
      () async {
    await signedInAgain();
    says = [
      {'active': true, 'createdAt': 42},
      {'active': false},
    ];
    show();
    // Between the first look and the one of the page that would follow it.
    await until(() {
      stored('At noon and at midnight.');
      return heard(ConduitEvents.chatsChanged)
          .any((e) => e.payload['chatId'] == chatId);
    });
    expect(await answers(), ['At noon and at midnight.']);
    expect(turns.isRunning(chatId), isFalse);
  });

  test('a finished chat is asked about once, and not read again', () async {
    await signedInAgain();
    stored('At noon and at midnight.');
    await runtime.container.read(libreChatSyncEngineProvider)!.pullChat(chatId);
    says = [
      {'active': false},
    ];
    final before = libreChat.fake.requests.length;
    show();
    show();
    while (asked == 0) {
      await pumpEventQueue();
    }
    await pumpEventQueue();
    expect(asked, 1);
    expect(libreChat.fake.requests, hasLength(before + 1));
  });
}
