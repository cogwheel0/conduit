import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpException;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullSync;
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

const _chat = 'chat-of-wren';

/// What becomes of a message sent to the server.
enum _Send {
  answered,

  /// The server has the message; its reply is lost.
  replyLost,

  /// It never arrived, and nothing says so.
  lost,

  /// Turned down before anything was written.
  refused,

  /// Being answered, until it is stopped.
  running,
}

/// Open WebUI, which writes a second person's turn into the chat itself, and
/// takes no save of the chat from them.
class _Web implements HttpClientAdapter {
  _Web(this.server);

  final FakeOpenWebUiServer server;
  _Send send = _Send.answered;

  /// Whether a read of the chat gets through, from the message on.
  bool readable = true;
  bool _sent = false;
  bool gone = false;

  /// Its owner deleted every message in it.
  bool emptied = false;

  /// Runs once the message is stored, before anything reads the chat again.
  void Function()? onStored;

  /// Runs as a read of the chat fails, from the message on.
  void Function()? onUnread;
  final sent = <Map<String, dynamic>>[];
  final _asked = Completer<void>();

  /// The request of the message that is [sending] has come. Fails where the send
  /// ends without one.
  Future<void> asked(Future<Object?> sending) => Future.any([
    _asked.future,
    sending.then((ended) => fail('Sent nothing, and ended with $ended.')),
  ]);
  final saves = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    ResponseBody json(Object? body, [int status = 200]) =>
        ResponseBody.fromString(
          jsonEncode(body),
          status,
          headers: {
            'content-type': ['application/json'],
          },
        );
    if (options.path == '/api/chat/completions') {
      final body = Map<String, dynamic>.from(options.data as Map);
      sent.add(body);
      if (!_asked.isCompleted) _asked.complete();
      _sent = true;
      if (send case _Send.answered || _Send.replyLost) {
        _write(body);
        onStored?.call();
      }
      if (send == _Send.running) {
        _write(body);
        await cancelFuture;
      }
      return switch (send) {
        _Send.answered => json({
          'choices': [
            {
              'message': {'content': 'Two.'},
            },
          ],
        }),
        _Send.refused => json({
          'detail': 'Chat continuation is not allowed.',
        }, 403),
        _ => throw DioException(
          requestOptions: options,
          error: const HttpException('Connection closed'),
        ),
      };
    }
    if (options.path == '/api/v1/chats/$_chat') {
      if (options.method != 'GET') {
        saves.add(options.method);
        return json({'detail': 'Prohibited'}, 401);
      }
      if (_sent && !readable) {
        onUnread?.call();
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'offline',
        );
      }
      if (gone) {
        return json({
          'detail': 'We could not find what you\'re looking for :/',
        }, 401);
      }
      final chat = server.getChatById(_chat)!;
      if (emptied) {
        (chat['chat'] as Map)['history'] = {
          'currentId': null,
          'messages': <String, Object?>{},
        };
      }
      return json(chat);
    }
    if (options.path == '/api/v1/users/user/settings') {
      return json({'ui': <String, Object?>{}});
    }
    return json({'run_ids': <String>[], 'task_ids': <String>[]});
  }

  void _write(Map<String, dynamic> body) {
    final question = Map<String, dynamic>.from(body['user_message'] as Map);
    final answerId = body['id'] as String;
    final chat = server.getChatById(_chat)!['chat'] as Map;
    final messages = Map<String, dynamic>.from(
      (chat['history'] as Map)['messages'] as Map,
    );
    messages[question['id'] as String] = {
      ...question,
      'user_id': FakeOpenWebUiServer.userId,
      'childrenIds': [answerId],
    };
    messages[answerId] = {
      'id': answerId,
      'parentId': question['id'],
      'childrenIds': <String>[],
      'role': 'assistant',
      'user_id': FakeOpenWebUiServer.userId,
      'content': 'Two.',
      'done': true,
      'timestamp': 9,
    };
    server.saveFromTask(_chat, {
      'history': {'currentId': answerId, 'messages': messages},
    });
  }

  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> _message(
  String id, {
  required String? parent,
  required String content,
  bool answer = false,
}) => {
  'id': id,
  'parentId': parent,
  'childrenIds': <String>[],
  'role': answer ? 'assistant' : 'user',
  'user_id': 'wren',
  'content': content,
  if (answer) 'done': true,
  'timestamp': 1,
};

void main() {
  late AppDatabase db;
  late AppDatabase device;
  late FakeOpenWebUiServer server;
  late ChatApp app;
  late _Web web;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 9000)
      ..seedChat(
        id: _chat,
        createdAt: 1,
        updatedAt: 1,
        ownerId: 'wren',
        takesReplies: true,
        blob: {
          'title': 'Herons',
          'history': {
            'currentId': 'a1',
            'messages': {
              'q1': {
                ..._message('q1', parent: null, content: 'Any herons?'),
                'user': {'id': 'wren', 'name': 'Wren'},
                'childrenIds': ['a1'],
              },
              'a1': _message('a1', parent: 'q1', content: 'One.', answer: true),
            },
          },
        },
      );
    app = ChatApp(
      db,
      device,
      ChatSyncClient(server),
      online: true,
      answering: server,
    );
    web = _Web(server);
    (app.container.read(apiServiceProvider)!).dio.httpClientAdapter = web;
    app.container
        .read(activeConversationProvider.notifier)
        .set(await app.container.read(loadConversationProvider(_chat).future));
    await pumpEventQueue();
  });
  tearDown(() async {
    await pumpEventQueue();
    app.container.dispose();
    await db.close();
    await device.close();
  });

  bool takesReplies() =>
      app.container.read(activeConversationTakesRepliesProvider);
  List<String> shown() => [
    for (final message in app.container.read(chatMessagesProvider))
      message.content,
  ];

  /// Sends [text], and says whether it was taken for sent.
  Future<({bool taken, Object? error})> send(String text) async {
    var taken = false;
    Object? error;
    try {
      await durableSend(
        app.container,
        text,
        null,
        onCommitted: () => taken = true,
      );
    } catch (thrown) {
      error = thrown;
    }
    await pumpEventQueue();
    return (taken: taken, error: error);
  }

  /// Nothing of the chat is on this device, nor on its way to the server but
  /// the message itself.
  Future<void> nothingKept() async {
    check(await db.chatsDao.getChat(_chat)).isNull();
    check(await db.messagesDao.getForChat(_chat)).isEmpty();
    check(await db.select(db.outboxOps).get()).isEmpty();
    final cached = await db.select(db.appCache).get();
    check(cached.where((row) => row.key.contains(_chat))).isEmpty();
    check(web.saves).isEmpty();
  }

  test('another person\'s chat is read-only as before, and says that it takes '
      'replies', () async {
    check(app.container.read(activeConversationReadOnlyProvider)).isTrue();
    check(takesReplies()).isTrue();
    check(comparisonAvailableIn(app.container.read, null)).isTrue();
    check(
      comparisonAvailableIn(
        app.container.read,
        app.container.read(activeConversationProvider),
      ),
    ).isFalse();
    await nothingKept();
  });

  test('a question names its author to everybody else', () async {
    final question = app.container.read(chatMessagesProvider).first;
    check(question.otherAuthorName('heron-1', 'Heron')).equals('Wren');
    check(question.otherAuthorName('wren', 'Wren R.')).isNull();
    // The account's own chat, brought along from another server.
    check(question.otherAuthorName('heron-1', 'Wren')).isNull();
    check(question.otherAuthorName(null, null)).isNull();
  });

  test('a reply goes to the server at once, after the newest message there, '
      'and nothing of the chat is kept here', () async {
    // The owner went on since the chat was opened.
    final chat = server.getChatById(_chat)!['chat'] as Map;
    server.saveFromTask(_chat, {
      'history': {
        'currentId': 'a2',
        'messages': {
          ...(chat['history'] as Map)['messages'] as Map,
          'q2': {
            ..._message('q2', parent: 'a1', content: 'And egrets?'),
            'childrenIds': ['a2'],
          },
          'a2': _message('a2', parent: 'q2', content: 'None.', answer: true),
        },
      },
    });

    check(await send('And storks?')).equals((taken: true, error: null));

    check(web.sent.single['chat_id']).equals(_chat);
    check((web.sent.single['user_message'] as Map)['parentId']).equals('a2');
    check(shown()).deepEquals([
      'Any herons?', 'One.', 'And egrets?', 'None.', 'And storks?', 'Two.', //
    ]);
    check(app.container.read(isChatStreamingProvider)).isFalse();
    await nothingKept();
  });

  test('a reply in a chat its owner has emptied starts it again', () async {
    web.emptied = true;
    check(await send('And storks?')).equals((taken: true, error: null));
    check((web.sent.single['user_message'] as Map)['parentId']).isNull();
    check(shown()).deepEquals(['And storks?', 'Two.']);
    await nothingKept();
  });

  test('a reply whose answer from the server is lost is looked up in the chat, '
      'and is there', () async {
    web.send = _Send.replyLost;
    check(await send('And storks?')).equals((taken: true, error: null));
    check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', 'Two.']);
    check(web.sent).length.equals(1);
    check(app.container.read(chatMessagesProvider).last)
        .has((it) => it.error, 'error')
        .isNull();
    await nothingKept();
  });

  test('so is one in a chat whose owner went on from an earlier message '
      'meanwhile', () async {
    web
      ..send = _Send.replyLost
      ..onStored = () {
        final chat = server.getChatById(_chat)!['chat'] as Map;
        final messages = (chat['history'] as Map)['messages'] as Map;
        server.saveFromTask(_chat, {
          'history': {
            'currentId': 'q2',
            'messages': {
              ...messages,
              'q2': _message('q2', parent: 'a1', content: 'And egrets?'),
            },
          },
        });
      };
    check(await send('And storks?')).equals((taken: true, error: null));
    check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', 'Two.']);
    check(web.sent).length.equals(1);
    await nothingKept();
  });

  for (final (what, how, stillAllowed, refusal) in [
    ('that never arrived', _Send.lost, true, SharedReplyRefusal.unreachable),
    ('turned down', _Send.refused, true, SharedReplyRefusal.refused),
    (
      'turned down because the owner allows none any more',
      _Send.refused,
      false,
      SharedReplyRefusal.notAllowed,
    ),
  ]) {
    test('a reply $what leaves the page as it was, for its words to be sent '
        'again', () async {
      web.send = how;
      final sending = send('And storks?');
      // Taken back once the chat was read before the send.
      if (!stillAllowed) {
        await web.asked(sending);
        server.setTakesReplies(_chat, false);
      }
      final (:taken, :error) = await sending;
      check(taken).isFalse();
      check(error)
          .isA<SharedReplyNotSent>()
          .has((it) => it.refusal, 'refusal')
          .equals(refusal);
      check(shown()).deepEquals(['Any herons?', 'One.']);
      check(takesReplies()).equals(stillAllowed);
      await nothingKept();
    });
  }

  test(
    'a reply that can\'t be looked up either stays on the page, and says that '
    'it may have arrived',
    () async {
      web
        ..send = _Send.lost
        ..readable = false;
      check(await send('And storks?')).equals((taken: true, error: null));
      check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', '']);
      final answer = app.container.read(chatMessagesProvider).last;
      check(answer.isStreaming).isFalse();
      check(answer.error?.failure?.known).equals(AnswerErrorCode.maybeSent);
      await nothingKept();
    },
  );

  for (final (arrived, sameSignIn) in [
    (false, true),
    (true, true),
    (false, false),
  ]) {
    test('one that can\'t be looked up either, with another chat open by then, '
        '${!sameSignIn
            ? 'is gone with the sign-in'
            : arrived
            ? 'is there once, as it had arrived,'
            : 'waits in its own chat'} when that is opened again', () async {
      final herons = app.container.read(activeConversationProvider)!;
      web
        ..send = arrived ? _Send.replyLost : _Send.lost
        ..readable = false
        ..onUnread = () => app.container
            .read(activeConversationProvider.notifier)
            .set(
              herons.copyWith(id: 'mine', userId: null, messages: const []),
            );
      await send('And storks?');
      check(shown()).isEmpty();
      web.readable = true;
      if (!sameSignIn) {
        app.container.invalidate(openWebUiAuthSessionEpochProvider);
      }

      app.container.invalidate(loadConversationProvider(_chat));
      final again = await app.container.read(
        loadConversationProvider(_chat).future,
      );
      app.container.read(activeConversationProvider.notifier).set(again);
      await pumpEventQueue();
      check(shown()).deepEquals([
        'Any herons?', 'One.', //
        if (sameSignIn) ...['And storks?', arrived ? 'Two.' : ''],
      ]);
      final last = app.container.read(chatMessagesProvider).last;
      check(last.error?.failure?.known).equals(
        sameSignIn && !arrived ? AnswerErrorCode.maybeSent : null,
      );
      await nothingKept();
    });
  }

  test(
    'Stop ends one\'s own answer there, and keeps nothing of it here',
    () async {
      web.send = _Send.running;
      final sending = durableSend(app.container, 'And storks?', null);
      await web.asked(sending);
      check(app.container.read(isOwnChatStreamingProvider)).isTrue();
      await app.container.read(stopGenerationSettledProvider)();
      await sending.then((_) {}, onError: (Object _) {});
      await pumpEventQueue();
      check(app.container.read(isChatStreamingProvider)).isFalse();
      check(shown()).contains('And storks?');
      await nothingKept();
    },
  );

  for (final gone in [false, true]) {
    test('nothing is sent once the owner allows no replies'
        '${gone ? ', or the chat is gone' : ''}', () async {
      gone ? web.gone = true : server.setTakesReplies(_chat, false);
      final (:taken, :error) = await send('And storks?');
      check(taken).isFalse();
      check(error)
          .isA<SharedReplyNotSent>()
          .has((it) => it.refusal, 'refusal')
          .equals(SharedReplyRefusal.notAllowed);
      check(web.sent).isEmpty();
      check(shown()).deepEquals(['Any herons?', 'One.']);
      check(takesReplies()).isFalse();
    });
  }

  test('a message in a chat that names an owner waits as any while the app '
      'does not know yet who is signed in', () async {
    final early = ChatApp(
      db,
      device,
      ChatSyncClient(server),
      online: false,
      knowsUser: false,
    );
    addTearDown(early.container.dispose);
    early.container
        .read(activeConversationProvider.notifier)
        .set(app.container.read(activeConversationProvider));
    check(
      chatSendRoute(
        chatSendRouteFactsFor(
          early.container,
          chat: early.container.read(activeConversationProvider),
        ),
      ),
    ).equals(ChatSendRoute.outbox);
  });

  test('no pull stores another person\'s chat', () async {
    final Conversation? read = await app.engine.pullChatNow(_chat);
    check(read?.messages).isNotNull().length.equals(2);
    await nothingKept();
  });

  test('nor one whose account leaves while the chat is read', () async {
    var asked = 0;
    final pull = PullSync(
      client: ChatSyncClient(server),
      db: db,
      locks: ConversationLocks(),
      readerAccountId: () => asked++ == 0 ? FakeOpenWebUiServer.userId : null,
    );
    check((await pull.pullChat(_chat))?.messages).isNotNull().length.equals(2);
    await nothingKept();
  });

  for (final readable in [true, false]) {
    test('what went with a reply that ${readable ? 'arrived' : 'may have '
              'arrived'} after a lost answer leaves the message box', () async {
      final tray = app.container.read(contextAttachmentsProvider.notifier);
      tray.addWeb(
        displayName: 'Tides',
        content: 'High at six.',
        url: 'https://tides.example',
      );
      web
        ..send = _Send.replyLost
        ..readable = readable;
      check(await send('And storks?')).equals((taken: true, error: null));
      check(app.container.read(contextAttachmentsProvider)).isEmpty();
      await nothingKept();
    });
  }

  test('what went with a reply that did not arrive stays in it', () async {
    final tray = app.container.read(contextAttachmentsProvider.notifier);
    tray.addWeb(
      displayName: 'Tides',
      content: 'High at six.',
      url: 'https://tides.example',
    );
    web.send = _Send.lost;
    check((await send('And storks?')).taken).isFalse();
    check(app.container.read(contextAttachmentsProvider)).length.equals(1);
  });
}
