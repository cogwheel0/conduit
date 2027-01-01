@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatSyncEngineProvider;
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/online.dart';
import 'support/window.dart';

/// A LibreChat chat that a window shows while another device has its server answer
/// in it.
void main() {
  const chatId = 'conv-tide';
  const root = '00000000-0000-0000-0000-000000000000';
  late CoreRuntime runtime;
  late FakeLibreChatChat libreChat;
  late EventBus events;
  late TurnsService turns;
  late ChatsService chats;
  late List<EventEnvelope> window;
  late Map<String, Object?> status;
  late DateTime now;
  Completer<void>? asking;
  Completer<void>? holdStatus;

  Map<String, dynamic> question(String id, String text, {String to = root}) => {
    'messageId': id,
    'parentMessageId': to,
    'isCreatedByUser': true,
    'text': text,
    'createdAt': '2026-12-01T10:00:00.000Z',
  };
  Map<String, dynamic> reply(String id, String text, {required String to}) => {
    'messageId': id,
    'parentMessageId': to,
    'isCreatedByUser': false,
    'text': '',
    'content': [
      {'type': 'text', 'text': text},
    ],
    'createdAt': '2026-12-01T10:00:05.000Z',
  };

  void stored(List<Map<String, dynamic>> more, {int minute = 0}) =>
      libreChat.fake.addConversation(
        chatId,
        title: 'Tides',
        updatedAt: DateTime.utc(2026, 12, 1, 10, minute),
        messageList: [
          question('q1', 'When is low tide?'),
          reply('a1', 'At noon.', to: 'q1'),
          ...more,
        ],
      );

  Iterable<FakeLibreChatRequest> asked(String path) =>
      libreChat.fake.requests.where((request) => request.path.contains(path));

  /// Completes as the server is next asked whether it writes an answer.
  Future<void> nextLook() => (asking = Completer<void>()).future;

  setUp(() async {
    final folder = Directory.systemTemp.createTempSync('librechat-elsewhere');
    addTearDown(() => folder.deleteSync(recursive: true));
    libreChat = await FakeLibreChatChat.start();
    addTearDown(libreChat.close);
    libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    status = {'active': false};
    holdStatus = null;
    libreChat.fake.on(
      'GET',
      '/api/agents/chat/status/$chatId',
      (_, _) async {
        final hold = holdStatus;
        final says = status;
        asking?.complete();
        asking = null;
        await hold?.future;
        return FakeLibreChatResponse.json(says);
      },
    );
    stored(const []);
    runtime = await startTestCore(folder, overrides: [onlineIsTheTests]);
    addTearDown(runtime.dispose);
    events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    now = DateTime.utc(2026, 12, 1, 12);
    chats = ChatsService(runtime.container, events: events, now: () => now)
      ..turns = turns;
    addTearDown(chats.dispose);
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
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
    check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
    await runtime.container.read(libreChatSyncEngineProvider)!.pull();
    window = <EventEnvelope>[];
    events.attach('window', window.add);
    // Opening it asks once.
    final opened = nextLook();
    subscribeWindow(events, turns, 'window', [chatId]);
    await opened;
    await pumpEventQueue();
    window.clear();
  });

  /// Completes once what the window has heard makes [ok] true.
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
      window.where((envelope) => envelope.event == event);

  Future<List<String>> shown() async => [
    for (final message in (await chats.get(chatId))!.messages) message.content,
  ];

  /// The window comes to the front, which lists the chats again, or the network
  /// returns.
  Future<void> comesBack(String how) async {
    now = now.add(const Duration(minutes: 1));
    if (how == 'front') {
      await chats.list();
      return;
    }
    await runtime.container.setOnline(false);
    await runtime.container.setOnline(true);
  }

  for (final how in ['front', 'online']) {
    final when = how == 'front'
        ? 'as the window comes to the front'
        : 'once the network is back';
    test('an answer begun elsewhere is a turn in the open chat $when', () async {
      final next = question('q2', 'And at spring tide?', to: 'a1');
      stored([next], minute: 1);
      status = {'active': true, 'createdAt': 43};
      await comesBack(how);
      await libreChat.streamOpened;
      libreChat
        ..pickedUp('a2', '')
        ..text('a2', 'At');
      await until(() => heard(ConduitEvents.turnDelta).isNotEmpty);
      check(heard(ConduitEvents.turnStarted).single.payload['messageId'])
          .equals('a2');
      check(turns.isRunning(chatId)).isTrue();

      stored([next, reply('a2', 'At one.', to: 'q2')], minute: 2);
      libreChat.finished('a2', 'At one.');
      await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      await until(
        () => heard(ConduitEvents.chatsChanged)
            .any((envelope) => envelope.payload['chatId'] == chatId),
      );
      check(await shown()).deepEquals([
        'When is low tide?',
        'At noon.',
        'And at spring tide?',
        'At one.',
      ]);
      // Its server can say for a moment longer that it writes. One look finds out.
      final sync = runtime.container.read(primarySyncProvider);
      await sync.requestPull(reason: 'test');
      await pumpEventQueue(times: 200);
      final before = asked('/chat/status/').length;
      final looked = nextLook();
      await sync.requestPull(reason: 'test');
      await looked;
      await pumpEventQueue(times: 200);
      check(asked('/chat/status/')).length.equals(before + 1);
      check(turns.isRunning(chatId)).isFalse();
      check(asked('/chat/stream/')).length.equals(1);
      check(heard(ConduitEvents.turnStarted)).length.equals(1);
    });

    test('one that ended elsewhere is in the open chat $when', () async {
      stored([
        question('q2', 'And at spring tide?', to: 'a1'),
        reply('a2', 'At one.', to: 'q2'),
      ], minute: 1);
      await comesBack(how);
      await until(() => heard(ConduitEvents.chatsChanged).isNotEmpty);
      check((await shown()).last).equals('At one.');
      check(heard(ConduitEvents.turnStarted)).isEmpty();
    });
  }

  test('a chat opened while another device has its server answer in it has the '
      'question before the answer has ended', () async {
    subscribeWindow(events, turns, 'window', const []);
    status = {
      'active': true,
      'createdAt': 43,
      'resumeState': {
        'userMessage': question('q2', 'And at spring tide?', to: 'a1'),
        'responseMessageId': 'a2',
        'aggregatedContent': [
          {'type': 'text', 'text': 'At'},
        ],
      },
    };
    subscribeWindow(events, turns, 'window', [chatId]);
    await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);
    check(heard(ConduitEvents.turnStarted).single.payload['messageId'])
        .equals('a2');
    const before = ['When is low tide?', 'At noon.', 'And at spring tide?'];
    check(await shown()).deepEquals(before);

    await libreChat.streamOpened;
    stored([
      question('q2', 'And at spring tide?', to: 'a1'),
      reply('a2', 'At one.', to: 'q2'),
    ], minute: 2);
    libreChat.finished('a2', 'At one.');
    await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
    await until(
      () => heard(ConduitEvents.chatsChanged)
          .any((envelope) => envelope.payload['chatId'] == chatId),
    );
    check(await shown()).deepEquals([...before, 'At one.']);
  });

  for (final how in ['front', 'online']) {
    test('the open chat is asked about while the list is still being read ($how)',
        () async {
      final list = Completer<FakeLibreChatResponse>();
      libreChat.fake.on('GET', '/api/convos', (_, _) => list.future);
      final looked = nextLook();
      final back = comesBack(how);
      await looked;
      list.complete(
        FakeLibreChatResponse.json({'conversations': <Object>[]}),
      );
      await back;
    });
  }

  test('a chat no window shows is not asked about, and one that is shown once',
      () async {
    final before = asked('/chat/status/').length;
    final looked = nextLook();
    await comesBack('front');
    await looked;
    await pumpEventQueue();
    check(asked('/chat/status/')).length.equals(before + 1);

    subscribeWindow(events, turns, 'window', const []);
    await runtime.container
        .read(primarySyncProvider)
        .requestPull(reason: 'test');
    await pumpEventQueue();
    check(asked('/chat/status/')).length.equals(before + 1);
  });

  /// Another pull of the list begins, and is through.
  Future<void> pulls() =>
      runtime.container.read(primarySyncProvider).requestPull(reason: 'test');

  test('a chat is not looked at once more after its window left it', () async {
    final before = asked('/chat/status/').length;
    final hold = holdStatus = Completer<void>();
    final looked = nextLook();
    await pulls();
    await looked;
    await pulls();
    holdStatus = null;
    subscribeWindow(events, turns, 'window', const []);
    hold.complete();
    await pumpEventQueue(times: 200);
    check(asked('/chat/status/')).length.equals(before + 1);
  });

  test('a look asked for while following found nothing is not lost', () async {
    status = {'active': true, 'createdAt': 43};
    final looked = nextLook();
    final first = holdStatus = Completer<void>();
    await pulls();
    await looked;
    // Found there, it is asked about once more to be followed: over by then.
    status = {'active': false};
    final following = nextLook();
    final second = holdStatus = Completer<void>();
    first.complete();
    await following;
    await pulls();
    status = {'active': true, 'createdAt': 44};
    holdStatus = null;
    second.complete();
    await libreChat.streamOpened;
  });
}
