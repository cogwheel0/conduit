/// Open WebUI's live pieces of an answer are numbered from 0.14 on, and the chat
/// as read says up to which one it goes: none is lost, and none comes twice.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';
import 'support/chat_transport_harness.dart';

/// A server that is in the middle of an answer. Its words repeat, so that only
/// their count tells them apart.
final class _Server implements HttpClientAdapter {
  _Server({this.numbered = true, this.chatId = 'conv-1'});

  final bool numbered;
  final String chatId;
  final socket = FakeSocketInjector();

  /// How many words it has written.
  int at = 0;

  /// How many of them an earlier run of it wrote, before a pause.
  int earlier = 0;
  int reads = 0;
  int failing = 0;

  /// The answer has ended: what is stored is final, and has no number.
  bool done = false;

  /// While set, an answer to a read waits for it, as it was when asked.
  Completer<void>? slow;

  /// Whether an answer that waited is made as it goes out, not as it was asked for.
  bool madeAsItGoes = false;

  static String words(int count) => 'ha ' * count;

  static List<Map<String, dynamic>> output(int count) => [
    {
      'type': 'message',
      'id': 'item-1',
      'role': 'assistant',
      'status': 'in_progress',
      'content': [
        {'type': 'output_text', 'text': words(count)},
      ],
    },
  ];

  /// Writes the next word; [lost] on its way to this device.
  void write({bool lost = false, int? number}) {
    at++;
    if (!lost) send(number ?? at - earlier);
  }

  void send(int number) => socket.emitChatEvent(
    'response:completion',
    {
      'type': 'response.output_text.delta',
      'item_id': 'item-1',
      'output_index': 0,
      'content_index': 0,
      'delta': 'ha ',
      if (numbered) 'sequence': number,
    },
    conversationId: chatId,
    messageId: 'msg-1',
  );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final resumed = options.path.endsWith('/resume');
    final isRead = resumed || options.path.endsWith(chatId);
    if (isRead) reads++;
    String body() => jsonEncode({
      'id': chatId,
      if (resumed) ...{
        'run_ids': ['task-1'],
        'task_ids': ['task-1'],
        'streams': [
          {'message_id': 'msg-1', 'output': output(at), 'sequence': at - earlier},
        ],
      },
      'chat': {
        'history': {
          'currentId': 'msg-1',
          'messages': {
            'msg-1': {
              'id': 'msg-1',
              'role': 'assistant',
              'content': words(at),
              'output': output(at),
              'done': done,
            },
          },
        },
      },
      if (numbered && !done) 'stream_sequences': {'msg-1': at - earlier},
    });
    final asked = body();
    final status = failing > 0 ? 502 : 200;
    if (failing > 0) failing--;
    if (isRead) await slow?.future;
    return ResponseBody.fromString(
      madeAsItGoes ? body() : asked,
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  void onTime(String description, Future<void> Function() body) =>
      test(description, () => onFakeTime(body));

  /// The answer as this device follows it: picked up where [server] is, or with
  /// [sent], from its first word.
  CallbackLog follow(_Server server, {bool sent = false}) {
    final log = CallbackLog(
      initialMessages: [
        ChatMessage(
          id: 'msg-1',
          role: 'assistant',
          content: _Server.words(server.at),
          output: sent ? null : _Server.output(server.at),
          timestamp: DateTime.utc(2026, 7, 14),
          isStreaming: true,
        ),
      ],
    );
    final stream = attachTransport(
      session: sent
          ? ChatCompletionSession.taskSocket(
              messageId: 'msg-1',
              sessionId: 'sess-1',
              conversationId: server.chatId,
              taskId: 'task-1',
            )
          : ChatCompletionSession.resumeSocket(
              messageId: 'msg-1',
              conversationId: server.chatId,
              taskId: 'task-1',
            ),
      log: log,
      api: buildFakeApi()..dio.httpClientAdapter = server,
      activeConversationId: server.chatId,
      socketService: MockSocketService(server.socket),
    );
    addTearDown(() {
      for (final dispose in stream.socketSubscriptions) {
        dispose();
      }
      stream.disposeWatchdog();
    });
    return log;
  }

  int shown(CallbackLog log) => 'ha'.allMatches(log.messages.last.content).length;

  for (final (what, sent, chatId) in [
    ('as a chat is opened again', false, 'conv-1'),
    ('after a moment offline', true, 'conv-1'),
    ('in a temporary chat', true, 'local:sess-1:tides'),
  ]) {
    onTime('a word lost $what comes with the next one', () async {
      final server = _Server(chatId: chatId);
      if (!sent) server.at = 3;
      final log = follow(server, sent: sent);
      if (sent) server.write();
      server.write(lost: true);
      server.slow = Completer();
      server.write();
      await pumpEventQueue();
      // One more while the chat is read.
      server.write();
      await pumpEventQueue();
      server.slow!.complete();
      await pumpEventQueue();
      check(shown(log)).equals(server.at);
      server.write();
      await pumpEventQueue();
      check(shown(log)).equals(server.at);
      check(log.messages.last.isStreaming).isTrue();
      check(server.reads).equals(1);
    });
  }

  onTime('a word that comes twice is shown once', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    server
      ..write()
      ..write()
      ..send(1)
      ..send(2)
      ..write();
    await pumpEventQueue();
    check(shown(log)).equals(3);
    check(server.reads).equals(1);
  });

  onTime('where the chat can\'t be read, the words that come are shown '
      'all the same', () async {
    final server = _Server()..failing = 100;
    final log = follow(server, sent: true);
    server
      ..write()
      ..write(lost: true);
    for (var i = 0; i < 4; i++) {
      server.write();
      await pumpEventQueue();
    }
    check(shown(log)).equals(server.at - 1);
  });

  // Which of the two it is can't be known: a word twice is better than one lost.
  for (final (what, paused) in [
    ('come twice', false),
    ('are of an unheard new run', true),
  ]) {
    onTime('where the chat can\'t be read, words that $what are shown', () async {
      final server = _Server();
      final log = follow(server, sent: true);
      for (var i = 0; i < 3; i++) {
        server.write();
      }
      await pumpEventQueue();
      server.failing = 100;
      if (paused) server.earlier = server.at;
      for (var number = 1; number <= 3; number++) {
        paused ? server.write() : server.send(number);
        await pumpEventQueue();
      }
      check(shown(log)).equals(6);
      check(server.reads).equals(3);
    });
  }

  onTime('an answer that goes on after a pause counts from one', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    server
      ..write()
      ..write();
    server.socket.emitChatEvent(
      'chat:completion',
      {'output': _Server.output(2)},
      conversationId: 'conv-1',
      messageId: 'msg-1',
    );
    server.earlier = 2;
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(3);
    check(server.reads).equals(0);
  });

  for (final (what, reconnects) in [
    ('its next words tell', false),
    ('the read after a reconnect tells', true),
  ]) {
    onTime('an answer that paused while this device was offline goes on: '
        '$what', () async {
      final server = _Server();
      final log = follow(server, sent: true);
      for (var i = 0; i < 40; i++) {
        server.write();
      }
      await pumpEventQueue();
      check(shown(log)).equals(40);
      // The pause is not heard, nor the first words after it.
      server.earlier = server.at;
      for (var i = 0; i < 12; i++) {
        server.write(lost: true);
      }
      if (reconnects) {
        server.socket.reconnects.add(null);
        await Future<void>.delayed(const Duration(seconds: 2));
        check(shown(log)).equals(server.at);
      }
      for (var i = 0; i < 3; i++) {
        server.write();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      check(shown(log)).equals(server.at);
      check(server.reads).equals(1);
    });
  }

  /// [server]'s answer paused, went on and wrote [lost] words, none of it heard.
  void pauseUnheard(_Server server, int lost) {
    server.earlier = server.at;
    for (var i = 0; i < lost; i++) {
      server.write(lost: true);
    }
  }

  onTime('what comes while the chat is read after an unheard pause stays', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    for (var i = 0; i < 40; i++) {
      server.write();
    }
    pauseUnheard(server, 1);
    final read = server.slow = Completer();
    server.write();
    await pumpEventQueue();
    server.slow = null;
    for (var i = 0; i < 3; i++) {
      server.write();
    }
    read.complete();
    await pumpEventQueue();
    check(shown(log)).equals(45);
    check(server.reads).equals(1);
  });

  onTime('an unheard pause is found out also after a read that told nothing '
      'new', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    for (var i = 0; i < 40; i++) {
      server.write();
    }
    server.send(40);
    await pumpEventQueue();
    check(shown(log)).equals(40);
    pauseUnheard(server, 12);
    for (var i = 0; i < 3; i++) {
      server.write();
      await pumpEventQueue();
    }
    check(shown(log)).equals(55);
    check(server.reads).equals(2);
  });

  onTime('an unheard pause is found out also where the first word that comes '
      'has a number the last read went past', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    for (var i = 0; i < 40; i++) {
      server.write();
    }
    for (var i = 0; i < 10; i++) {
      server.write(lost: true);
    }
    server.socket.reconnects.add(null);
    await Future<void>.delayed(const Duration(seconds: 2));
    check(shown(log)).equals(50);
    pauseUnheard(server, 44);
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(95);
    check(server.reads).equals(2);
  });

  onTime('a word that comes while the chat is read, and is in it, asks nothing', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    server
      ..write()
      ..write(lost: true);
    final read = server.slow = Completer();
    server.write();
    await pumpEventQueue();
    // The read's answer, made late, has these.
    server
      ..write()
      ..write();
    server.madeAsItGoes = true;
    read.complete();
    await pumpEventQueue();
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(server.at);
    check(server.reads).equals(1);
  });

  onTime('a read that began before the one last taken changes nothing, in a '
      'temporary chat', () async {
    final server = _Server(chatId: 'local:sess-1:tides');
    final log = follow(server, sent: true);
    for (var i = 0; i < 40; i++) {
      server.write();
    }
    final older = server.slow = Completer();
    server.socket.reconnects.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    check(server.reads).equals(1);
    server.slow = null;
    pauseUnheard(server, 0);
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(41);
    older.complete();
    await pumpEventQueue();
    check(shown(log)).equals(41);
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(42);
    check(server.reads).equals(2);
  });

  onTime('a read is taken also where an older one was while it was out, in a '
      'temporary chat', () async {
    final server = _Server(chatId: 'local:sess-1:tides');
    final log = follow(server, sent: true);
    for (var i = 0; i < 40; i++) {
      server.write();
    }
    for (var i = 0; i < 10; i++) {
      server.write(lost: true);
    }
    final older = server.slow = Completer();
    server.socket.reconnects.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    pauseUnheard(server, 4);
    final newer = server.slow = Completer();
    server.write();
    await pumpEventQueue();
    server.slow = null;
    older.complete();
    await pumpEventQueue();
    check(shown(log)).equals(50);
    newer.complete();
    await pumpEventQueue();
    check(shown(log)).equals(55);
    check(server.reads).equals(2);
  });

  onTime('a read that says the answer is done brings all of it, though a later '
      'one was taken', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    server
      ..write()
      ..write(lost: true);
    final gap = server.slow = Completer();
    server.write();
    await pumpEventQueue();
    server
      ..write(lost: true)
      ..write();
    // Nothing is heard for a while, so the chat is read beside that.
    final older = server.slow = Completer();
    while (server.reads < 2) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    // The gap's read leaves the last word waiting, which is read for at once.
    server.slow = null;
    gap.complete();
    await pumpEventQueue();
    check(server.reads).equals(3);
    check(shown(log)).equals(5);
    for (var i = 0; i < 3; i++) {
      server.write(lost: true);
    }
    server
      ..done = true
      ..madeAsItGoes = true;
    older.complete();
    await pumpEventQueue();
    check(shown(log)).equals(8);
    check(log.messages.last.isStreaming).isFalse();
    check(server.reads).equals(3);
  });

  onTime('an unheard pause is found out also where a word that came twice waits, '
      'and the next has a gap before it', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    for (var i = 0; i < 40; i++) {
      server.write();
    }
    final read = server.slow = Completer();
    server.send(1);
    await pumpEventQueue();
    server.slow = null;
    pauseUnheard(server, 2);
    server.write();
    read.complete();
    await pumpEventQueue();
    check(shown(log)).equals(43);
    check(server.reads).equals(2);
  });

  onTime('two unheard pauses in a row are both found out', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    for (var i = 0; i < 4; i++) {
      server.write();
    }
    for (var run = 0; run < 2; run++) {
      pauseUnheard(server, 0);
      server.write();
      await pumpEventQueue();
      check(shown(log)).equals(server.at);
    }
  });

  onTime('an unheard pause behind a lost word leaves nothing of the old run to '
      'come twice', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    final read = server.slow = Completer();
    server
      ..write()
      ..write(lost: true)
      ..write()
      ..write()
      ..write(lost: true)
      ..write();
    await pumpEventQueue();
    server.slow = null;
    pauseUnheard(server, 0);
    server.write();
    read.complete();
    await pumpEventQueue();
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(server.at);
  });

  for (final (what, type, payload) in [
    ('done', 'chat:completion', {'done': true}),
    ('stopped', 'chat:runs:cancel', <String, dynamic>{}),
    (
      'failed',
      'chat:message:error',
      {
        'done': true,
        'error': {'content': 'Out of tides.'},
      },
    ),
  ]) {
    onTime('what waits is shown as the answer is $what without its words, in a '
        'temporary chat', () async {
      final server = _Server(chatId: 'local:sess-1:tides');
      final log = follow(server, sent: true);
      server
        ..write()
        ..write(lost: true);
      final read = server.slow = Completer();
      server
        ..write()
        ..write();
      await pumpEventQueue();
      server.socket.emitChatEvent(
        type,
        payload,
        conversationId: server.chatId,
        messageId: 'msg-1',
      );
      read.complete();
      await pumpEventQueue();
      check(shown(log)).equals(3);
      check(log.messages.last.isStreaming).isFalse();
    });
  }

  onTime('a word that waited when the answer paused is not put into what '
      'follows', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    for (var i = 0; i < 5; i++) {
      server.write();
    }
    // One is lost, and the chat can't be read as the next comes.
    server
      ..write(lost: true)
      ..failing = 1
      ..write();
    await pumpEventQueue();
    check(shown(log)).equals(5);
    server.earlier = server.at;
    server.write(lost: true);
    for (var i = 0; i < 4; i++) {
      server.write();
      await pumpEventQueue();
    }
    check(shown(log)).equals(server.at);
    check(server.reads).isLessOrEqual(3);
  });

  onTime('a read from before a pause is not taken after it', () async {
    final server = _Server();
    final log = follow(server, sent: true);
    server
      ..write()
      ..write(lost: true);
    final read = server.slow = Completer();
    server.write();
    await pumpEventQueue();
    server.slow = null;
    server.socket.emitChatEvent(
      'chat:completion',
      {'output': _Server.output(3)},
      conversationId: 'conv-1',
      messageId: 'msg-1',
    );
    server.earlier = 3;
    server.write();
    read.complete();
    await pumpEventQueue();
    server.write();
    await pumpEventQueue();
    check(shown(log)).equals(5);
  });

  onTime('a server without numbers is followed as ever, and the end of the '
      'answer has all of it', () async {
    final server = _Server(numbered: false);
    final log = follow(server, sent: true);
    server
      ..write()
      ..write(lost: true)
      ..write();
    await pumpEventQueue();
    check(shown(log)).equals(2);
    check(server.reads).equals(0);
    server.socket.emitChatEvent(
      'chat:completion',
      {'done': true, 'output': _Server.output(server.at)},
      conversationId: 'conv-1',
      messageId: 'msg-1',
    );
    await pumpEventQueue();
    check(shown(log)).equals(3);
  });
}
