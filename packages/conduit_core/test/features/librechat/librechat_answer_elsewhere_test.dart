/// A LibreChat chat that is open here while another device has its server answer in
/// it: the answer goes on in its row as the chat list is pulled, as on coming to the
/// front.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/two_kinds_device.dart';

const _chat = 'conv-tides';
const _root = '00000000-0000-0000-0000-000000000000';

Map<String, dynamic> _question(String id, String text, {String parent = _root}) => {
  'messageId': id,
  'parentMessageId': parent,
  'isCreatedByUser': true,
  'text': text,
  'createdAt': '2026-12-01T10:00:00.000Z',
};

Map<String, dynamic> _reply(String id, String text, {required String to}) => {
  'messageId': id,
  'parentMessageId': to,
  'isCreatedByUser': false,
  'text': '',
  'content': [
    {'type': 'text', 'text': text},
  ],
  'createdAt': '2026-12-01T10:00:05.000Z',
};

void main() {
  late TwoKindsDevice device;
  late ProviderContainer app;
  late ScriptedLibreChat chat;
  late FakeAppLifecycle lifecycle;
  late Map<String, Object?> status;
  Completer<void>? asking;
  var online = true;
  final clock = _Clock();

  Iterable<FakeLibreChatRequest> askedStatus() => device.libreChat.requests.where(
    (request) => request.path.contains('/chat/status/'),
  );

  /// Completes as the server is next asked whether it writes an answer.
  Future<void> nextLook() => (asking = Completer<void>()).future;

  void stored(List<Map<String, dynamic>> more, {int minute = 0}) =>
      device.libreChat.addConversation(
        _chat,
        title: 'Tides',
        updatedAt: DateTime.utc(2026, 12, 1, 10, minute),
        messageList: [
          _question('q1', 'When is low tide?'),
          _reply('a1', 'At noon.', to: 'q1'),
          ...more,
        ],
      );

  setUp(() async {
    device = await TwoKindsDevice.open();
    addTearDown(device.close);
    online = true;
    chat = ScriptedLibreChat(device.libreChat);
    status = {'active': false};
    device.libreChat.on(
      'GET',
      '/api/agents/chat/status/$_chat',
      (_, _) {
        asking?.complete();
        asking = null;
        return FakeLibreChatResponse.json(status);
      },
    );
    stored(const []);
    final before = await device.start(save: ['owui']);
    final account = await device.addLibreChat(before);
    await before.opened();
    await before.switcher.useLibreChat(account.id);
    await _reaches(before.container, libreChatStreamClientProvider, _there);
    await before.container.read(libreChatSyncEngineProvider)!.pullChat(_chat);
    before.container.dispose();
    lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    app = (await device.start(
      overrides: [
        appLifecycleProvider.overrideWithValue(lifecycle),
        isOnlineProvider.overrideWith((ref) => online),
        syncClockProvider.overrideWithValue(clock),
      ],
    )).container;
    app.listen(chatMessagesProvider, (_, _) {});
    await _reaches(app, libreChatStreamClientProvider, _there);
    await app.read(libreChatPrimarySyncProvider).requestPull(reason: 'test');
    // Opening it asks once.
    final opened = nextLook();
    app
        .read(activeConversationProvider.notifier)
        .set(await app.read(loadConversationProvider(_chat).future));
    await opened;
    await pumpEventQueue();
  });

  String answer() => [
    for (final message in app.read(chatMessagesProvider))
      '${message.isStreaming ? '… ' : ''}'
            '${message.isStreaming ? app.read(streamingContentProvider) ?? message.content : message.content}',
  ].join(' | ');

  Future<void> shows(String text) async {
    if (answer() == text) return;
    final done = Completer<void>();
    void look() {
      if (!done.isCompleted && answer() == text) done.complete();
    }

    final watches = [
      app.listen(chatMessagesProvider, (_, _) => look()),
      app.listen(streamingContentProvider, (_, _) => look()),
    ];
    look();
    await done.future;
    for (final watch in watches) {
      watch.close();
    }
  }


  /// The app comes to the front, or is online again.
  void comesBack(String how, {int after = 60}) {
    clock.now += after;
    if (how == 'front') {
      lifecycle
        ..emit(AppLifecyclePhase.paused)
        ..emit(AppLifecyclePhase.resumed);
      return;
    }
    for (online in [false, true]) {
      app
        ..invalidate(isOnlineProvider)
        ..read(isOnlineProvider);
    }
  }

  for (final how in ['front', 'online']) {
    // The server may name the question before the list's pull has brought it.
    for (final listed in [true, false]) {
      test('an answer begun elsewhere goes on in the open chat, '
          '${how == 'front' ? 'as the app comes to the front' : 'once online again'}'
          '${listed ? '' : ', though the list does not say that it changed'}',
          () async {
        check(answer()).equals('When is low tide? | At noon.');
        final question = _question('q2', 'And at spring tide?', parent: 'a1');
        if (listed) stored([question], minute: 1);
        status = {'active': true, 'createdAt': 78};
        final followed = chat.nextStream;
        comesBack(how);
        await followed;
        chat
          ..created('q2', 'And at spring tide?', parent: 'a1')
          ..text('a2', 'At');
        await shows('When is low tide? | At noon. | And at spring tide? | … At');

        stored([question, _reply('a2', 'At one.', to: 'q2')], minute: 2);
        chat.finish('a2', 'At one.');
        await shows('When is low tide? | At noon. | And at spring tide? | At one.');
        check(chat.starts).isEmpty();
      });
    }
  }

  test('an answer that has ended here is not followed again while its server '
      'still says that it writes', () async {
    status = {'active': true, 'createdAt': 78};
    final followed = chat.nextStream;
    comesBack('front');
    await followed;
    chat
      ..created('q2', 'And at spring tide?', parent: 'a1')
      ..text('a2', 'At');
    const all = 'When is low tide? | At noon. | And at spring tide?';
    await shows('$all | … At');
    stored([
      _question('q2', 'And at spring tide?', parent: 'a1'),
      _reply('a2', 'At one.', to: 'q2'),
    ], minute: 2);
    chat.finish('a2', 'At one.');
    await shows('$all | At one.');

    final looked = nextLook();
    comesBack('front');
    await looked;
    await pumpEventQueue();
    check(chat.streams).length.equals(1);
    check(answer()).equals('$all | At one.');

    // The next one is.
    status = {'active': true, 'createdAt': 79};
    final next = chat.nextStream;
    comesBack('front');
    await next;
  });

  for (final how in ['front', 'online']) {
    test('the open chat is asked about before the list is read, and only then '
        '($how)', () async {
      final before = device.libreChat.requests.length;
      final pulls = app.read(libreChatListPullsProvider);
      comesBack(how);
      // The app can ask for more than one pull at once.
      app.read(libreChatPrimarySyncProvider).requestPull(reason: 'test').ignore();
      await _reaches(app, libreChatListPullsProvider, (now) => now >= pulls + 2);
      await pumpEventQueue();
      final paths = [
        for (final request in device.libreChat.requests.skip(before))
          request.path,
      ];
      check(paths.first).contains('/chat/status/');
      check(paths.where((path) => path.contains('/chat/status/')))
          .length
          .equals(1);
    });
  }

  test('the open chat is asked about though a pull hangs since before the app was '
      'away', () async {
    final list = Completer<FakeLibreChatResponse>();
    final reached = Completer<void>();
    device.libreChat.on('GET', '/api/convos', (_, _) {
      if (!reached.isCompleted) reached.complete();
      return list.future;
    });
    comesBack('front');
    await reached.future;
    final looked = nextLook();
    comesBack('front', after: 2);
    await looked;
    list.complete(
      FakeLibreChatResponse.json({'conversations': <Object>[]}),
    );
  });

  test('the open chat is asked about again once online, though the list is still '
      'being read', () async {
    final list = Completer<FakeLibreChatResponse>();
    final reached = Completer<void>();
    device.libreChat.on('GET', '/api/convos', (_, _) {
      if (!reached.isCompleted) reached.complete();
      return list.future;
    });
    comesBack('front');
    await reached.future;
    final looked = nextLook();
    comesBack('online', after: 1);
    await looked;
    list.complete(
      FakeLibreChatResponse.json({'conversations': <Object>[]}),
    );
  });

  test('a chat in which nothing runs is asked about once each time, and is not '
      'read again', () async {
    final before = askedStatus().length;
    for (var i = 1; i <= 2; i++) {
      final pulls = app.read(libreChatListPullsProvider);
      final looked = nextLook();
      comesBack('front');
      await _reaches(app, libreChatListPullsProvider, (now) => now > pulls);
      await looked;
      await pumpEventQueue();
      check(askedStatus()).length.equals(before + i);
    }
    check(answer()).equals('When is low tide? | At noon.');
  });

  test('a chat that ends in a stopped answer is read again once, not each time',
      () async {
    stored([
      _question('q2', 'And at spring tide?', parent: 'a1'),
      {..._reply('a2', 'At', to: 'q2'), 'unfinished': true},
    ], minute: 1);
    // The list's own pull reads its messages, not the chat by itself.
    Iterable<FakeLibreChatRequest> read() => device.libreChat.requests.where(
      (request) => request.path.endsWith('/convos/$_chat'),
    );
    Future<void> looks() async {
      final pulls = app.read(libreChatListPullsProvider);
      final looked = nextLook();
      comesBack('front');
      await looked;
      await _reaches(app, libreChatListPullsProvider, (now) => now > pulls);
      await pumpEventQueue();
    }

    await looks();
    await shows('When is low tide? | At noon. | And at spring tide? | At');
    // Ends once the chat was read again, and that is noted.
    Future<LibreChatReplyLook> look() => lookAtLibreChatReply(
      app,
      _chat,
      Future.value(
        app
            .read(activeConversationProvider)!
            .copyWith(messages: app.read(chatMessagesProvider)),
      ),
    );
    check(await look()).equals(LibreChatReplyLook.readAgain);
    final before = read().length;
    check(await look()).equals(LibreChatReplyLook.nothing);
    await looks();
    check(read()).length.equals(before);
  });

  test('nobody is asked about a chat that is no LibreChat chat of the account',
      () async {
    final before = askedStatus().length;
    app.read(activeConversationProvider.notifier).clear();
    final pulls = app.read(libreChatListPullsProvider);
    comesBack('front');
    await _reaches(app, libreChatListPullsProvider, (now) => now > pulls);
    await pumpEventQueue();
    check(askedStatus()).length.equals(before);
  });
}

class _Clock implements SyncClock {
  int now = DateTime.utc(2026, 12, 1, 12).millisecondsSinceEpoch ~/ 1000;

  @override
  int nowEpochSeconds() => now;
}

bool _there(Object? value) => value != null;

Future<void> _reaches<T>(
  ProviderContainer app,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = app.listen<T>(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}
