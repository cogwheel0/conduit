@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:fake_async/fake_async.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart' show testDaemonPaths;

/// Answers this Mac did not run (another device, a scheduled task) notify
/// as the phone's do: the last `chat:completion` frame on the server's
/// socket, once, unless the daemon announced that answer itself.
void main() {
  late _Socket socket;
  late ProviderContainer container;
  late EventBus events;
  late List<EventEnvelope> heard;
  late Set<String> announced;
  late NotificationsService notifications;

  setUp(() {
    socket = _Socket();
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWith((ref) => ref.watch(_socketInUse)),
        apiServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWith(_Settings.new),
        settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            name: 'Robin',
            role: 'user',
          ),
        ),
      ],
    );
    container.read(_socketInUse.notifier).use(socket);
    events = EventBus();
    heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    announced = <String>{};
    notifications = NotificationsService(
      container,
      events: events,
      announced: announced.contains,
      answerGrace: const Duration(milliseconds: 20),
    );
  });

  tearDown(() {
    notifications.dispose();
    container.dispose();
  });

  test('settings and notification changes follow their own visible fields', () {
    final settings = CoreSettingsService(container, events: events);
    addTearDown(settings.dispose);
    final notifier = container.read(appSettingsProvider.notifier) as _Settings;
    notifier.toggleEnter();
    expect(heard.map((event) => event.event), [ConduitEvents.settingsChanged]);
    heard.clear();
    notifier.soundOff();
    notifier.soundOff();
    expect(heard.map((event) => event.event), [
      ConduitEvents.notificationsChanged,
    ]);
  });

  // Waiting for You on the Mac: its switch, and a waiting chat's alert
  // routed by the core's rule, as the phone's is.
  test('a chat waiting for the user follows Waiting for You', () async {
    final notifier = container.read(appSettingsProvider.notifier) as _Settings;
    notifier.alertsOn();
    NotifySurface route({bool foreground = false, bool viewing = false}) =>
        notifications
            .route(
              NotificationRouteParams(
                kind: NotifyKind.waiting,
                foreground: foreground,
                viewing: viewing,
              ),
            )
            .surface;
    expect(notifications.get().waiting, isTrue);
    expect(route(), NotifySurface.system);
    expect(route(foreground: true, viewing: true), NotifySurface.suppressed);

    final turnedOff = await notifications.set(
      const NotificationSettingsPatch(waiting: false),
    );
    expect(turnedOff.waiting, isFalse);
    expect(route(), NotifySurface.suppressed);
  });

  Map<String, dynamic> frame(
    String chatId,
    String messageId, {
    bool done = true,
    String content = 'High tide at six.',
    String title = 'Tide tables',
  }) => <String, dynamic>{
    'chat_id': chatId,
    'message_id': messageId,
    'data': <String, dynamic>{
      'type': 'chat:completion',
      'data': <String, dynamic>{
        'done': done,
        'content': content,
        'title': title,
      },
    },
  };

  List<AnswerNotice> answered() => <AnswerNotice>[
    for (final e in heard)
      if (e.event == ConduitEvents.notificationsAnswered)
        AnswerNotice.fromJson(e.payload),
  ];

  // The grace runs on fake time: past it, every notice due has been told.
  void grace(FakeAsync async) => async.elapse(const Duration(milliseconds: 80));

  test('a finished answer from elsewhere notifies once', () {
    fakeAsync((async) {
      socket.chat(frame('tides', 'reply-1', done: false));
      socket.chat(frame('tides', 'reply-1'));
      // The same last frame again (a replay): no second notice.
      socket.chat(frame('tides', 'reply-1'));
      grace(async);
      expectOneNotice(answered());
    });
  });

  test('an answer in a chat still called New Chat gives no title', () {
    fakeAsync((async) {
      socket.chat(frame('tides', 'reply-1', title: 'New Chat'));
      grace(async);
      expect(answered().single.title, '');
    });
  });

  test('an answer this daemon announced is left to turn.finished', () {
    fakeAsync((async) {
      announced.add('reply-2');
      socket.chat(frame('harbour', 'reply-2'));
      // Announced only after the frame came, within the grace.
      socket.chat(frame('harbour', 'reply-3'));
      announced.add('reply-3');
      grace(async);
      expect(answered(), isEmpty);
    });
  });

  test('a malformed frame or another event says nothing', () {
    fakeAsync((async) {
      socket.chat(<String, dynamic>{'data': 'not a map'});
      socket.chat(<String, dynamic>{
        'chat_id': 'tides',
        'data': <String, dynamic>{'type': 'chat:title'},
      });
      grace(async);
      expect(answered(), isEmpty);
    });
  });

  test('an answer heard before another account took over is not told', () {
    fakeAsync((async) {
      socket.chat(frame('tides', 'reply-1'));
      container.read(settledActiveAccountIdProvider.notifier).state =
          'account-sky';
      grace(async);
      expect(answered(), isEmpty, reason: "the last account's answer");
    });
  });

  test('an answer the next socket replays is told once', () {
    fakeAsync((async) {
      socket.chat(frame('tides', 'reply-1'));
      // The socket is replaced within the grace; the new one replays it.
      final next = _Socket();
      container.read(_socketInUse.notifier).use(next);
      async.flushMicrotasks();
      next.chat(frame('tides', 'reply-1'));
      grace(async);
      next.chat(frame('tides', 'reply-1'));
      grace(async);
      expectOneNotice(answered());
    });
  });

  test('once disposed, a change of settings says nothing', () {
    notifications.dispose();
    (container.read(appSettingsProvider.notifier) as _Settings).soundOff();
    expect(heard, isEmpty);
  });

  test("over a container an app shares, answers are the app's to tell", () {
    fakeAsync((async) {
      notifications.dispose();
      final shared = NotificationsService(
        container,
        events: events,
        announced: announced.contains,
        answerGrace: const Duration(milliseconds: 20),
        announcesAnswers: false,
      );
      addTearDown(shared.dispose);
      socket.chat(frame('tides', 'reply-1'));
      grace(async);
      expect(answered(), isEmpty);
    });
  });

  group('Open WebUI chats waiting', waitingChats);

  test('an answer heard on a socket since replaced is not told', () {
    fakeAsync((async) {
      socket.chat(frame('tides', 'reply-1'));
      container.read(_socketInUse.notifier).use(_Socket());
      async.flushMicrotasks();
      grace(async);
      expect(answered(), isEmpty, reason: "the last socket's answer");
    });
  });
}

/// An Open WebUI chat waiting on the user (an approval the server reports,
/// a question a window's turn was asked) reaches the windows as
/// `notifications.waiting`, from the core's announcer, as it opens and as it
/// closes, and again for a window that subscribes while it is open.
void waitingChats() {
  late ProviderContainer container;
  late EventBus events;
  late List<WaitingNotice> told;
  late NotificationsService notifications;

  setUp(() {
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWith((ref) => null),
        apiServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWith(_Settings.new),
        settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
        openWebUiWaitingFormsProvider.overrideWith(_NoForms.new),
        openWebUiLivePromptProvider.overrideWith(_NoLivePrompt.new),
        conversationsProvider.overrideWith(_NoChats.new),
      ],
    );
    events = EventBus();
    told = <WaitingNotice>[];
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.notificationsWaiting) {
        told.add(WaitingNotice.fromJson(envelope.payload));
      }
    });
    notifications = NotificationsService(container, events: events);
  });

  tearDown(() {
    notifications.dispose();
    container.dispose();
  });

  PendingApprovalChatIds pending() =>
      container.read(pendingApprovalChatIdsProvider.notifier);

  test('a chat that comes to wait for an approval is told, and its end', () {
    pending().set('tide-tables', pending: true);
    expect(told, hasLength(1));
    final opened = told.single;
    expect(opened.chatId, 'tide-tables');
    expect(opened.open, isTrue);
    expect(notifications.waiting, [opened]);

    pending().set('tide-tables', pending: false);
    expect(
      told.last,
      WaitingNotice(key: opened.key, chatId: 'tide-tables', open: false),
    );
    expect(notifications.waiting, isEmpty);
  });

  test("a question a window's turn is asked is told while it is live; a "
      "saved one is the server's approval, told once", () {
    ChatPromptState state(ChatPromptDto? prompt) =>
        ChatPromptState(chatId: 'kiln-log', prompt: prompt);
    events.emit(
      ConduitEventSpecs.chatPromptsChanged,
      state(
        const ChatPromptDto(
          id: 'ask-1',
          chatId: 'kiln-log',
          kind: ChatPromptKind.confirmation,
          expiresAtMs: 1893456000000,
        ),
      ),
      scope: 'kiln-log',
    );
    expect(told.single.chatId, 'kiln-log');
    expect(told.single.open, isTrue);
    events.emit(
      ConduitEventSpecs.chatPromptsChanged,
      state(null),
      scope: 'kiln-log',
    );
    expect(told.last.key, told.first.key);
    expect(told.last.open, isFalse);

    told.clear();
    events.emit(
      ConduitEventSpecs.chatPromptsChanged,
      state(
        const ChatPromptDto(
          id: 'saved-1',
          chatId: 'kiln-log',
          kind: ChatPromptKind.toolApproval,
        ),
      ),
      scope: 'kiln-log',
    );
    expect(told, isEmpty);
  });

  test("a form the core keeps for its chat is told once, one it doesn't keep "
      'too', () async {
    for (final (chatId, kept) in [('berth-plan', true), ('temporary:1', false)]) {
      told.clear();
      final forms = container.read(openWebUiWaitingFormsProvider.notifier);
      final prompt = ChatPromptDto(
        id: 'form-$chatId',
        chatId: chatId,
        kind: ChatPromptKind.elicitation,
        expiresAtMs: 1893456000000,
      );
      events.emit(
        ConduitEventSpecs.chatPromptsChanged,
        ChatPromptState(chatId: chatId, prompt: prompt),
        scope: chatId,
      );
      // The core keeps it as soon as it shows.
      if (kept) forms.remember(chatId, DateTime.utc(2100));
      await pumpEventQueue();
      expect(told.where((notice) => notice.open), hasLength(1), reason: chatId);

      events.emit(
        ConduitEventSpecs.chatPromptsChanged,
        ChatPromptState(chatId: chatId),
        scope: chatId,
      );
      if (kept) forms.forget(chatId);
      await pumpEventQueue();
      expect(told.last, told.first.copyWith(open: false), reason: chatId);
      expect(notifications.waiting, isEmpty, reason: chatId);
    }
  });

  test("another backend's waiting prompt is left to its own request", () {
    announceWaitingPrompt(
      container,
      const WaitingPromptOpened(
        'hermes:gateway-1:ask-1',
        scope: NotificationScope.hermes('gateway-1'),
        chatId: 'local:hermes_s1',
        group: 'chat:local:hermes_s1',
      ),
    );
    expect(told, isEmpty);
  });

  test('another account taking charge ends what the last one waited on', () {
    pending().set('tide-tables', pending: true);
    (container.read(settledActiveAccountIdProvider.notifier) as _SettledAccount)
        .switchTo('account-sam');
    expect(told.last.open, isFalse);
    expect(notifications.waiting, isEmpty);
  });

  test(
    'a window that subscribes is sent again what is still waiting',
    () async {
      pending().set('tide-tables', pending: true);
      pending().set('kiln-log', pending: true);
      pending().set('kiln-log', pending: false);
      final pipe = StreamChannelController<String>(sync: true);
      final session = RpcSession(
        sessionId: 'mac',
        channel: pipe.local,
        system: SystemService(
          paths: testDaemonPaths,
          platform: 'macos',
          daemonVersion: '0.0.0-test',
          requestStop: (_) => fail('nothing here stops the host'),
        ),
        events: events,
        services: () => CoreServices(notifications: notifications),
      );
      unawaited(session.listen());
      final client = json_rpc.Peer(pipe.foreign);
      final replayed = <WaitingNotice>[];
      registerEventSink(
        client,
        onEvent: (envelope) {
          if (envelope.event == ConduitEvents.notificationsWaiting) {
            replayed.add(WaitingNotice.fromJson(envelope.payload));
          }
        },
      );
      unawaited(client.listen());
      addTearDown(() async {
        await client.close();
        await session.close();
      });
      await client.sendRequest(
        ConduitMethods.systemHandshake,
        HandshakeRequest(
          protocolVersion: kConduitProtocolVersion,
          clientName: 'test',
          clientVersion: '0.0.0',
          windowKind: WindowKind.headless,
          locale: 'en',
        ).toJson(),
      );
      await client.sendRequest(
        ConduitMethods.eventsSubscribe,
        const EventSubscription().toJson(),
      );
      expect(replayed, [told.first]);
    },
  );

  test('not over a container an app shares: the app alerts itself', () {
    notifications.dispose();
    notifications = NotificationsService(
      container,
      events: events,
      announcesAnswers: false,
    );
    pending().set('tide-tables', pending: true);
    expect(told, isEmpty);
  });
}

class _NoForms extends OpenWebUiWaitingForms {
  @override
  Map<String, DateTime> build() => const {};
}

class _NoLivePrompt extends OpenWebUiLivePromptNotifier {
  @override
  OpenWebUiLivePromptState? build() => null;
}

class _NoChats extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

void expectOneNotice(List<AnswerNotice> notices) {
  expect(notices, hasLength(1));
  expect(notices.single.chatId, 'tides');
  expect(notices.single.messageId, 'reply-1');
  expect(notices.single.title, 'Tide tables');
}

class _Socket implements SocketService {
  final List<SocketChatEventHandler> _chat = <SocketChatEventHandler>[];

  void chat(Map<String, dynamic> event) {
    for (final handler in List.of(_chat)) {
      handler(event, null);
    }
  }

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    _chat.add(handler);
    return SocketEventSubscription(() => _chat.remove(handler));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The socket in use, which a switch replaces.
final _socketInUse = NotifierProvider<_SocketInUse, SocketService?>(
  _SocketInUse.new,
);

class _SocketInUse extends Notifier<SocketService?> {
  @override
  SocketService? build() => null;

  // ignore: use_setters_to_change_properties
  void use(SocketService socket) => state = socket;
}

/// The settings, which a test may change.
class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();

  void toggleEnter() => state = state.copyWith(sendOnEnter: !state.sendOnEnter);

  void soundOff() => state = state.copyWith(notificationSound: false);

  void alertsOn() => state = state.copyWith(
    notificationsEnabled: true,
    notificationSystem: true,
  );

  @override
  Future<void> setNotificationWaitingEnabled(bool value) async =>
      state = state.copyWith(notificationWaitingEnabled: value);
}

/// The account the socket belongs to, settled: notifications carry its
/// scope.
class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'account-robin';

  // ignore: use_setters_to_change_properties
  void switchTo(String accountId) => state = accountId;
}
