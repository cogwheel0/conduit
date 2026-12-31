@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatStreamClientProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatSyncEngineProvider;
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show loadConversationProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/window.dart';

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

  Future<void> signIn() async {
    final events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    final signedIn =
        await LibreChatService(
          runtime.container,
          events: events,
          accounts: accounts,
        ).signIn(
          LibreChatSignIn(
            url: libreChat.url,
            email: 'avery@example.com',
            password: 'pw-avery',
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
    Future<CoreRuntime> start() => startTestCore(
      temporary,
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
