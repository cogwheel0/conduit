import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpException;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/undecided_replies.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/shared_chat.dart';
import 'package:conduit_core/models/user.dart';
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

  /// Not written yet, until it is stopped.
  held,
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

  /// Answers a read of the chat in the server's place, by its number.
  ResponseBody? Function(int read)? onRead;
  int reads = 0;

  /// Runs as the account's settings are read, before a message goes out.
  void Function()? onSettings;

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
      if (send == _Send.held) await cancelFuture;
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
      if (onRead?.call(++reads) case final answer?) return answer;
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
    if (options.path == '/api/v1/files/tides') {
      return json({
        'id': 'tides',
        'filename': 'Tides.pdf',
        'meta': {'name': 'Tides.pdf', 'content_type': 'application/pdf'},
      });
    }
    if (options.path == '/api/v1/users/user/settings') {
      onSettings?.call();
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

class _Input implements ComposerDraftInput {
  String text = '';
  void Function()? _listener;

  @override
  void addListener(void Function() listener) => _listener = listener;
  @override
  void removeListener(void Function() listener) => _listener = null;
  @override
  void replacePlainText(String text) {
    this.text = text;
    _listener?.call();
  }

  @override
  String snapshotDraft() => text.isEmpty
      ? ''
      : jsonEncode({'v': 1, 'text': text, 'mentions': const []});
  @override
  bool restoreDraft(String snapshot) {
    replacePlainText(switch (snapshot) {
      '' => '',
      _ => (jsonDecode(snapshot) as Map)['text'] as String,
    });
    return true;
  }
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
  late ChatSyncClient client;
  late _Web web;

  /// Ends the wait for the next look for a reply that may have arrived.
  late Completer<void> nextLook;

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
      client = ChatSyncClient(server),
      online: true,
      answering: server,
      also: [
        undecidedReplyPauseProvider.overrideWithValue(
          (_) => (nextLook = Completer<void>()).future,
        ),
      ],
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
    // Two accounts can go by one name.
    check(question.otherAuthorName('heron-1', 'Wren')).equals('Wren');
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

  for (final sent in [false, true]) {
    test('a reply stopped ${sent ? 'as it is on its way' : 'before it goes out'} is not '
        'told as refused: it stands with an empty answer', () async {
      web.send = _Send.held;
      void stop() => app.container.read(stopGenerationProvider)();
      if (!sent) web.onSettings = stop;
      final sending = send('And storks?');
      if (sent) {
        await web.asked(sending);
        stop();
      }
      check((await sending).error).isNull();
      check(web.sent).length.equals(sent ? 1 : 0);
      check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', '']);
      final answer = app.container.read(chatMessagesProvider).last;
      check(answer.isStreaming).isFalse();
      if (!sent) check(answer.error).isNull();
      await nothingKept();
    });
  }

  for (final (what, how, stillAllowed, refusal) in [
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

  /// Runs [then] once no request can be under way any more.
  Future<T> later<T>(Future<T> Function() then) => withClock(
    Clock(() => DateTime.now().add(requestMayBeUnderWay)),
    then,
  );

  late _Input input;
  late ComposerDraftBinding binding;

  /// What the message box holds, once it is the chat's on show.
  Future<Future<String> Function()> openBox() async {
    input = _Input();
    binding = ComposerDraftBinding(
      input,
      boxes: app.container.read(messageBoxesProvider),
      onFailure: (_, _) => fail('Nothing is read or stored.'),
    );
    addTearDown(binding.dispose);
    var bound = Future<void>.value();
    app.container.listen(
      composerDraftContextProvider,
      (_, chat) => bound = binding.bind(chat),
      fireImmediately: true,
    );
    return () async {
      await app.container.pump();
      await bound;
      return input.text;
    };
  }

  for (final (arrived, sameSignIn) in [
    (false, true),
    (true, true),
    (false, false),
  ]) {
    test('one that can\'t be looked up either, with another chat open by then: '
        '${!sameSignIn
            ? 'its words go with the sign-in'
            : arrived
            ? 'it is there once, as it had arrived'
            : 'its words are in its own chat\'s box'} when that is opened '
        'again', () async {
      final box = await openBox();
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
      check(await box()).isEmpty();
      web.readable = true;
      if (!sameSignIn) {
        app.container.invalidate(openWebUiAuthSessionEpochProvider);
      }

      app.container.invalidate(loadConversationProvider(_chat));
      final again = await later(
        () => app.container.read(loadConversationProvider(_chat).future),
      );
      check(await box()).isEmpty();
      app.container.read(activeConversationProvider.notifier).set(again);
      await pumpEventQueue();
      check(shown()).deepEquals([
        'Any herons?', 'One.', //
        if (arrived) ...['And storks?', 'Two.'],
      ]);
      check(await box()).equals(sameSignIn && !arrived ? 'And storks?' : '');
      await nothingKept();
    });
  }

  /// Opens the chat again, as the server has it now.
  Future<void> openAgain() async {
    web.readable = true;
    app.container.read(activeConversationProvider.notifier).clear();
    app.container.invalidate(loadConversationProvider(_chat));
    app.container
        .read(activeConversationProvider.notifier)
        .set(await app.container.read(loadConversationProvider(_chat).future));
    await pumpEventQueue();
  }

  for (final laterLost in [false, true]) {
    test('the next copy of the chat gives the words of one that did not arrive '
        'back, whatever becomes of the one sent then'
        '${laterLost ? ', also one found later' : ''}', () async {
      final box = await openBox();
      web
        ..send = _Send.lost
        ..readable = false;
      await send('And storks?');
      check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', '']);
      check(await box()).isEmpty();
      web
        ..readable = true
        ..send = laterLost ? _Send.replyLost : _Send.answered;
      check(
        await later(() => send('Or egrets?')),
      ).equals((taken: true, error: null));
      final after = ['Any herons?', 'One.', 'Or egrets?', 'Two.'];
      check(shown()).deepEquals(after);
      check(await box()).equals('And storks?');
      check((web.sent.last['user_message'] as Map)['parentId']).equals('a1');
      await openAgain();
      check(shown()).deepEquals(after);
      check(await box()).equals('And storks?');
      await nothingKept();
    });
  }

  test('words that come back while another reply goes out wait until the box is '
      'rid of that', () async {
    final box = await openBox();
    web
      ..send = _Send.lost
      ..readable = false;
    await send('And storks?');
    web
      ..readable = true
      ..send = _Send.answered;
    check(await box()).isEmpty();
    input.replacePlainText('Or egrets?');
    // As the phones' message box sends what it holds.
    await later(
      () => binding.whileSending(() async {
        final (origin, sent, edits) = (
          app.container.read(composerDraftContextProvider),
          input.snapshotDraft(),
          binding.draftEdits,
        );
        check((await send('Or egrets?')).taken).isTrue();
        await binding.markSent(origin, sent, edits: edits);
        if (input.snapshotDraft() == sent) input.replacePlainText('');
      }),
    );
    check(await box()).equals('And storks?');
  });

  test('what went with one that did not arrive comes back with its words',
      () async {
    final box = await openBox();
    app.container
        .read(contextAttachmentsProvider.notifier)
        .addWeb(
          displayName: 'Tides',
          content: 'High at six.',
          url: 'https://tides.example',
        );
    web
      ..send = _Send.lost
      ..readable = false;
    await durableSend(app.container, 'And storks?', ['tides']);
    check(app.container.read(contextAttachmentsProvider)).isEmpty();
    await later(openAgain);
    check(await box()).equals('And storks?');
    check(app.container.read(attachedFilesProvider)).single
      ..has((it) => it.fileId, 'id').equals('tides')
      ..has((it) => it.fileName, 'name').equals('Tides.pdf')
      ..has(isSendableTrayFile, 'can be sent').isTrue();
    check(
      app.container.read(contextAttachmentsProvider),
    ).single.has((it) => it.displayName, 'name').equals('Tides');
  });

  test('so does what a queued one had with it, which was in no box', () async {
    web
      ..send = _Send.lost
      ..readable = false;
    await durableSend(
      app.container,
      'And storks?',
      null,
      contextAttachments: const [
        ChatContextAttachment(
          id: 'tides',
          type: ChatContextAttachmentType.web,
          displayName: 'Tides',
          url: 'https://tides.example',
          content: 'High at six.',
        ),
      ],
    );
    check(app.container.read(contextAttachmentsProvider)).isEmpty();
    final box = await openBox();
    await later(openAgain);
    check(await box()).equals('And storks?');
    check(
      app.container.read(contextAttachmentsProvider),
    ).single.has((it) => it.displayName, 'name').equals('Tides');
  });

  test('one that arrives between two reads is not taken for lost', () async {
    final box = await openBox();
    web
      ..send = _Send.lost
      ..readable = false;
    await send('And storks?');
    web.readable = true;
    client.onRead = (_) {
      client.onRead = null;
      // It is there now, on a branch somebody has left; and what was just read
      // is out of date for the sync, which gives nothing.
      web._write(web.sent.last);
      final chat = server.getChatById(_chat)!['chat'] as Map;
      server.saveFromTask(_chat, {
        'history': {
          'currentId': 'q2',
          'messages': {
            ...(chat['history'] as Map)['messages'] as Map,
            'q2': _message('q2', parent: 'a1', content: 'And egrets?'),
          },
        },
      });
      unawaited(app.container.read(chatLocksProvider).runBarrier(() async {}));
    };
    await later(openAgain);
    check(client.onRead).isNull();
    check(shown()).deepEquals(['Any herons?', 'One.', 'And egrets?']);
    check(await box()).isEmpty();
  });

  test('a broken answer to the look for one costs nothing of the chat',
      () async {
    web
      ..send = _Send.lost
      ..readable = false;
    await send('And storks?');
    await app.engine.close();
    web
      ..reads = 0
      ..onRead = (read) => read == 1
          ? null
          : ResponseBody.fromString(
              '[]',
              200,
              headers: {
                'content-type': ['application/json'],
              },
            );
    await openAgain();
    check(web.reads).equals(2);
    check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', '']);
  });

  for (final fails in [false, true]) {
    test('an account that changes during that look gets nothing of the chat'
        '${fails ? ', though it fails' : ''}', () async {
      web
        ..send = _Send.lost
        ..readable = false;
      await send('And storks?');
      await app.engine.close();
      web
        ..readable = true
        ..reads = 0
        ..onRead = (read) {
          if (read == 1) return null;
          app.switchTo(
            const User(
              id: 'ida',
              username: 'ida',
              email: 'ida@example.test',
              role: 'user',
            ),
          );
          return fails ? ResponseBody.fromString('', 500) : null;
        };
      app.container.invalidate(loadConversationProvider(_chat));
      await check(
        app.container.read(loadConversationProvider(_chat).future),
      ).throws<OpenWebUiConversationOwnershipException>();
      check(web.reads).equals(2);
    });
  }

  test('a copy that says nothing of it leaves one waiting', () async {
    final chat = app.container.read(activeConversationProvider)!;
    final reply = [
      for (final (id, role) in [('q9', 'user'), ('a9', 'assistant')])
        ChatMessage(
          id: id,
          role: role,
          content: role == 'user' ? 'And storks?' : '',
          timestamp: DateTime.utc(2026),
        ),
    ];
    final whole = server.getChatById(_chat)!;
    final replies = UndecidedReplies()..add(_chat, reply);
    for (final (why, copy, response, asked) in [
      ('asked for before', chat, whole, <List<ChatMessage>>[]),
      ('one branch', chat, null, [reply]),
      ('no box', withChatWriteAccess(chat, false), whole, [reply]),
    ]) {
      check(
        because: why,
        replies.settle(copy, response, asked).messages.last.id,
      ).equals('a9');
      check(because: why, replies.takeReturned(_chat)).isEmpty();
    }
    final settled = replies.settle(chat, whole, [reply]);
    check(settled.messages).length.equals(2);
    check(replies.takeReturned(_chat)).deepEquals(['And storks?']);
    check(replies.takeReturned(_chat)).isEmpty();
  });

  test('the chat opened at once says that one may have arrived: its request can '
      'still be under way', () async {
    final box = await openBox();
    web
      ..send = _Send.lost
      ..readable = false;
    await send('And storks?');
    await openAgain();
    check(shown()).deepEquals(['Any herons?', 'One.', 'And storks?', '']);
    check(
      app.container.read(chatMessagesProvider).last.error?.failure?.known,
    ).equals(AnswerErrorCode.maybeSent);
    check(await box()).isEmpty();
    await later(openAgain);
    check(shown()).deepEquals(['Any herons?', 'One.']);
    check(await box()).equals('And storks?');
  });

  for (final arrives in [true, false]) {
    test('a reply whose connection broke may still be under way: it is looked '
        'for until ${arrives ? 'it is there' : 'it can\'t be any more'}', () async {
      final box = await openBox();
      web.send = _Send.lost;
      var now = DateTime.now();
      check(
        await withClock(Clock(() => now), () => send('And storks?')),
      ).equals((taken: true, error: null));
      final waiting = ['Any herons?', 'One.', 'And storks?', ''];
      check(shown()).deepEquals(waiting);
      check(
        app.container.read(chatMessagesProvider).last.error?.failure?.known,
      ).equals(AnswerErrorCode.maybeSent);

      nextLook.complete();
      await pumpEventQueue();
      check(shown()).deepEquals(waiting);
      check(await box()).isEmpty();

      if (arrives) web._write(web.sent.single);
      now = now.add(requestMayBeUnderWay);
      nextLook.complete();
      await pumpEventQueue();
      check(shown()).deepEquals([
        'Any herons?', 'One.', //
        if (arrives) ...['And storks?', 'Two.'],
      ]);
      check(app.container.read(chatMessagesProvider).last.error).isNull();
      check(await box()).equals(arrives ? '' : 'And storks?');
      check(nextLook.isCompleted).isTrue();
      await nothingKept();
    });
  }

  test('while an answer is written elsewhere no look for one is used up', () async {
    final box = await openBox();
    web.send = _Send.lost;
    var now = DateTime.now();
    await withClock(Clock(() => now), () => send('And storks?'));
    void elsewhere({required bool streams}) => app.container
        .read(chatMessagesProvider.notifier)
        .setMessages([
          ChatMessage(
            id: 'long',
            role: 'assistant',
            content: 'Once upon',
            timestamp: DateTime.utc(2026),
            isStreaming: streams,
            metadata: const {'transport': kDirectTransport},
          ),
        ]);
    final herons = app.container.read(activeConversationProvider)!;
    app.container
        .read(activeConversationProvider.notifier)
        .set(herons.copyWith(id: 'mine', userId: null, messages: const []));
    elsewhere(streams: true);
    check(app.container.read(isChatStreamingProvider)).isTrue();
    now = now.add(requestMayBeUnderWay);
    web.onRead = (_) => null;
    for (final _ in [...undecidedReplyLooks, ...undecidedReplyLooks]) {
      nextLook.complete();
      await pumpEventQueue();
    }
    check(web.reads).equals(0);

    elsewhere(streams: false);
    nextLook.complete();
    await pumpEventQueue();
    check(web.reads).equals(1);
    check(app.container.read(undecidedRepliesProvider).hasAny(_chat)).isFalse();
    await openAgain();
    check(await box()).equals('And storks?');
  });

  test('one that waits ends with its sign-in, also after the last look', () async {
    web.send = _Send.lost;
    var now = DateTime.now();
    await withClock(Clock(() => now), () => send('And storks?'));
    web.readable = false;
    now = now.add(requestMayBeUnderWay);
    final undecided = app.container.read(undecidedRepliesProvider);
    final reply = withClock(Clock(() => now), () => undecided.of(_chat)).single;
    for (final _ in undecidedReplyLooks) {
      nextLook.complete();
      await pumpEventQueue();
    }
    var over = false;
    unawaited(undecided.settled(reply).then((_) => over = true));
    await pumpEventQueue();
    check(over).isFalse();
    app.container.invalidate(openWebUiAuthSessionEpochProvider);
    app.container.read(undecidedRepliesProvider);
    await pumpEventQueue();
    check(over).isTrue();
    check(undecided.arrived(reply)).isNull();
  });

  test('one that waits can be put away', () async {
    final box = await openBox();
    web
      ..send = _Send.lost
      ..readable = false;
    await send('And storks?');
    await openAgain();
    final messages = app.container.read(chatMessagesProvider);
    bool canGo(ChatMessage message) =>
        app.container.read(replyMayHaveArrivedProvider(message.id));
    check(messages.map(canGo)).deepEquals([false, false, true, false]);
    check(messagesSeenToGo(messages, [messages[2].id])).equals(1);
    check(messagesSeenToGo(messages, [messages[0].id])).equals(2);
    check(
      await deleteChatMessageGroup(app.container, [messages[2].id]),
    ).equals(ChatMessageDeleteOutcome.deleted);
    check(shown()).deepEquals(['Any herons?', 'One.']);
    await later(openAgain);
    check(shown()).deepEquals(['Any herons?', 'One.']);
    check(await box()).isEmpty();
    await nothingKept();
  });

  test('one that waits has its file by name', () async {
    web
      ..send = _Send.lost
      ..readable = false;
    await durableSend(app.container, 'And storks?', ['tides']);
    // With no box to go back to, it is on the page.
    server.setTakesReplies(_chat, false);
    await openAgain();
    final question = app.container.read(chatMessagesProvider)[2];
    check(question.files).isNotNull().single
      ..has((it) => it['name'], 'name').equals('Tides.pdf')
      ..has((it) => it['content_type'], 'type').equals('application/pdf');
  });

  test('one that arrived on a branch left since is not there twice, read '
      'without the sync either', () async {
    web
      ..send = _Send.replyLost
      ..readable = false
      ..onStored = () {
        final chat = server.getChatById(_chat)!['chat'] as Map;
        server.saveFromTask(_chat, {
          'history': {
            'currentId': 'q2',
            'messages': {
              ...(chat['history'] as Map)['messages'] as Map,
              'q2': _message('q2', parent: 'a1', content: 'And egrets?'),
            },
          },
        });
      };
    await send('And storks?');
    await app.engine.close();
    await openAgain();
    check(shown()).deepEquals(['Any herons?', 'One.', 'And egrets?']);
  });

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
    String? reader = FakeOpenWebUiServer.userId;
    final pull = PullSync(
      client: ChatSyncClient(server)..onRead = (_) => reader = null,
      db: db,
      locks: ConversationLocks(),
      readerAccountId: () => reader,
    );
    check((await pull.pullChat(_chat))?.messages).isNotNull().length.equals(2);
    check(reader).isNull();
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

  test('what went with a reply turned down stays in it', () async {
    final tray = app.container.read(contextAttachmentsProvider.notifier);
    tray.addWeb(
      displayName: 'Tides',
      content: 'High at six.',
      url: 'https://tides.example',
    );
    web.send = _Send.refused;
    check((await send('And storks?')).taken).isFalse();
    check(app.container.read(contextAttachmentsProvider)).length.equals(1);
  });
}
