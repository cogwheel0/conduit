import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_transport_dispatch.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/missed_answer_ends.dart';
import 'package:conduit_core/features/notifications/services/notification_event_classifier.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

import '../../services/support/streaming_fakes.dart';

const _words = 'Low tide at six.';

final class _Posted implements NotificationDeliveryPort {
  final posted = <AppNotification>[];

  @override
  int nextNotificationId() => 1;

  @override
  Future<bool> ready() async => true;

  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  }) async {
    posted.add(notification);
    return true;
  }

  @override
  Future<void> cancel(int id, {required String tag}) async {}
}

final class _NoSound implements NotificationSoundPort {
  @override
  Future<void> play() async {}
}

/// A connection that takes what the app sends and leads nowhere.
final class _Wire extends io.Socket {
  _Wire()
    : super(
        io.io('http://localhost:19500', <String, dynamic>{
          'autoConnect': false,
          'forceNew': true,
          'reconnection': false,
        }).io,
        '/',
        <String, dynamic>{},
      );

  @override
  void packet(Map packet) {}
}

final class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];
}

/// An answer in an Open WebUI chat, streamed by the app's own dispatch over the real
/// [SocketService], and the app's notifications as it wires them.
final class _Answer {
  _Answer(
    this.async,
    Map<String, dynamic> stored,
    Object? children, {
    String title = 'New Chat',
  }) {
    service = SocketService(
      lifecycle: lifecycle,
      serverConfig: const ServerConfig(
        id: 'test',
        name: 'Harbour',
        url: 'https://owui.example',
      ),
      socketFactory: (_, _, _) {
        final socket = _Wire();
        sockets.add(socket);
        return socket;
      },
    );
    final answer = ChatMessage(
      id: 'msg-1',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026),
      isStreaming: true,
    );
    final chat = Conversation(
      id: 'conv-1',
      title: title,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      messages: [answer],
    );
    final api = fakeApi(FakeChatServer([stored], children: children));
    container = ProviderContainer(
      overrides: [
        appLifecycleProvider.overrideWithValue(lifecycle),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(service),
        activeConversationProvider.overrideWithBuild((_, _) => chat),
        chatMessagesProvider.overrideWith(_Messages.new),
      ],
    );
    final router = NotificationRouter(
      readSettings: () => const AppSettings(
        notificationsEnabled: true,
        notificationInAppBanner: true,
        notificationSystem: true,
        notificationChatEnabled: true,
      ),
      readActiveView: () => ActiveView(
        chatId: onScreen ? 'conv-1' : null,
        openWebUiAccountId: 'test',
      ),
      isAppForeground: () => service.isAppForeground,
      localNotifications: delivery,
      sound: _NoSound(),
      showInAppBanner: banners.add,
      onChannelUnread: (_) {},
    );
    // As the app's NotificationSocketListener and LocalReplyNotificationBridge do.
    service.addChatEventHandler(
      requireFocus: false,
      handler: (event, _) {
        final told = const NotificationEventClassifier().classifyChatEvent(
          event,
          currentUserId: 'me',
          scope: 'owui:test',
        );
        if (told != null) router.route(told);
      },
    );
    container.read(missedAnswerEndsProvider).stream.listen(router.route);
    service.connect();
    async.flushMicrotasks();
    connects();
    container.read(chatMessagesProvider.notifier).setMessages([answer]);
    dispatchChatTransport(
      ref: container,
      session: ChatCompletionSession.taskSocket(
        messageId: 'msg-1',
        sessionId: 'sess-1',
        conversationId: 'conv-1',
        taskId: 'task-1',
      ),
      assistantMessageId: 'msg-1',
      modelId: 'model-1',
      modelItem: const <String, dynamic>{},
      activeConversationId: 'conv-1',
      api: api,
      socketService: service,
      workerManager: WorkerManager(maxConcurrentTasks: 1),
      webSearchEnabled: false,
      imageGenerationEnabled: false,
      isBackgroundFlow: false,
      modelUsesReasoning: false,
      toolsEnabled: false,
      isTemporary: false,
    );
    async.flushMicrotasks();
  }

  final FakeAsync async;
  final lifecycle = FakeAppLifecycle();
  final sockets = <io.Socket>[];
  final delivery = _Posted();
  final banners = <AppNotification>[];
  bool onScreen = true;
  late final SocketService service;
  late final ProviderContainer container;

  void leaves() {
    lifecycle
      ..emit(AppLifecyclePhase.hidden)
      ..emit(AppLifecyclePhase.paused);
    async.flushMicrotasks();
  }

  void connects() {
    sockets.last
      ..connected = true
      ..id = 'sess-1'
      ..emitReserved('connect');
    async.flushMicrotasks();
  }

  void _sends(Map<String, dynamic> data) {
    // It reaches the app over a live connection only.
    if (!service.isConnected) return;
    sockets.last.emitReserved('events', <String, dynamic>{
      'chat_id': 'conv-1',
      'message_id': 'msg-1',
      'data': {'type': 'chat:completion', 'data': data},
    });
    async.flushMicrotasks();
  }

  void lastWords() => _sends({
    'choices': [
      {
        'delta': {'content': _words},
        'finish_reason': 'stop',
      },
    ],
  });

  void lastEvent() =>
      _sends({'done': true, 'content': _words, 'title': 'Tides'});

  void pass(int seconds) => async.elapse(Duration(seconds: seconds));

  void close() {
    container.dispose();
    service.dispose();
    async.flushMicrotasks();
  }
}

void main() {
  // The server has named the chat meanwhile, and the event that says so is lost, too.
  Map<String, dynamic> stored(Map<String, dynamic> answer) => {
    ...serverChat([answer]),
    'title': 'Tides',
  };
  final whole = stored(serverAssistantMessage(content: _words));

  void run(
    String name,
    void Function(_Answer it) body, {
    Map<String, dynamic>? chat,
    Object? children,
    String title = 'New Chat',
  }) => test(name, () {
    fakeAsync((async) {
      final it = _Answer(async, chat ?? whole, children, title: title);
      body(it);
      it.close();
    });
  });

  String? called(_Answer it) =>
      it.container.read(activeConversationProvider)?.title;

  void isOver(_Answer it) {
    it.pass(120);
    final answer = it.container.read(chatMessagesProvider).last;
    check(answer.isStreaming).isFalse();
    check(answer.content).equals(_words);
  }

  for (final (how, ends) in <(String, void Function(_Answer))>[
    (
      'its last event comes at once',
      (it) => it
        ..lastWords()
        ..lastEvent(),
    ),
    (
      'its last event comes 3 seconds after its last words',
      (it) => it
        ..lastWords()
        ..pass(3)
        ..lastEvent(),
    ),
    ('its last event is lost', (it) => it.lastWords()),
    ('all of its events are lost', (it) {}),
    (
      'the network is gone just then',
      (it) {
        it.service.updateNetworkAvailability(false);
        it
          ..lastWords()
          ..lastEvent()
          ..pass(20);
        it.service.updateNetworkAvailability(true);
        it.async.flushMicrotasks();
        it.connects();
      },
    ),
  ]) {
    run('an answer that ends while the app is away is told of once, where '
        '$how', (it) {
      it.leaves();
      ends(it);
      isOver(it);
      final told = it.delivery.posted.single;
      check(told.kind).equals(NotificationKind.chatCompletion);
      check(told.scope).equals('owui:test');
      check(told.sourceId).equals('conv-1');
      check(told.title).equals('Tides');
      check(told.body).equals(_words);
      check(told.dedupKey).equals('owui:test|chat:conv-1:msg-1');
      check(it.banners).isEmpty();
      // The chat's page has the name, too.
      check(called(it)).equals('Tides');
    });
  }

  run(
    'the name a chat was given here stays, though the server still has another as '
    'its answer is found finished',
    title: 'My own tides',
    (it) {
      it.leaves();
      isOver(it);
      check(it.delivery.posted).length.equals(1);
      check(called(it)).equals('My own tides');
    },
  );

  run(
    'a chat the server has not named yet keeps waiting for its name',
    chat: {...whole, 'title': 'New Chat'},
    (it) {
      it.leaves();
      isOver(it);
      check(called(it)).equals('New Chat');
    },
  );

  run(
    'an answer that failed while the app is away is told of as failed, without its '
    'words, where all of its events are lost',
    chat: stored(
      serverAssistantMessage(
        content: _words,
        error: {'content': 'The model is busy.'},
      ),
    ),
    (it) {
      it
        ..leaves()
        ..pass(120);
      final told = it.delivery.posted.single;
      check(told.kind).equals(NotificationKind.replyFailed);
      check(told.body).isEmpty();
      check(told.title).equals('Tides');
      check(told.dedupKey).equals('owui:test|chat:conv-1:msg-1');
    },
  );

  // The server leaves the notice to the last reply (`has_upcoming_reply`).
  Map<String, Object?> child(String type, String status) => {
    'id': 'child-1',
    'title': 'Tide tables',
    'type': type,
    'status': status,
    'created_at': 1767225600,
  };
  final waits = {
    ...whole,
    'chat': {
      'history': {
        'messages': {
          'msg-1': serverAssistantMessage(content: _words),
          'user-2': {
            'id': 'user-2',
            'role': 'user',
            'parentId': 'msg-1',
            'content': 'And high tide?',
            'meta': {'status': 'pending'},
          },
        },
      },
    },
  };
  for (final (what, chat, children, tells) in [
    ('a sub-agent still works', whole, [child('subagent', 'running')], false),
    ('a sub-agent waits', whole, [child('subagent', 'waiting')], false),
    ('a command still runs', whole, [child('process', 'running')], false),
    ('a message waits its turn', waits, null, false),
    ('a sub-agent is done', whole, [child('subagent', 'done')], true),
    ('only a timer is set', whole, [child('timer', 'scheduled')], true),
    ('the server fails to say', whole, FakeChatServer.failure, true),
  ]) {
    run(
      'an end that is found is ${tells ? '' : 'not '}told of where $what',
      (it) {
        it
          ..leaves()
          ..lastWords();
        isOver(it);
        check(it.delivery.posted).length.equals(tells ? 1 : 0);
      },
      chat: chat,
      children: children,
    );
  }

  run('in front, over another page, an end that is found and then told by the '
      'server shows once', (it) {
    it
      ..onScreen = false
      ..lastWords()
      ..pass(3)
      ..lastEvent();
    isOver(it);
    check(it.banners).length.equals(1);
    check(it.delivery.posted).isEmpty();
  });

  run('an end that is found in the chat on screen tells nothing', (it) {
    it.lastWords();
    isOver(it);
    check(it.banners).isEmpty();
    check(it.delivery.posted).isEmpty();
  });

  run('an answer that was stopped tells nothing', (it) {
    it.container
        .read(chatMessagesProvider.notifier)
        .cancelActiveMessageStream();
    it.leaves();
    it.pass(120);
    check(it.banners).isEmpty();
    check(it.delivery.posted).isEmpty();
  });
}
