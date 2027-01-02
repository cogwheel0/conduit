import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart' show ChatCompletionStopped;
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// Open WebUI, which answers each message.
class _Web implements HttpClientAdapter {
  /// Runs as the account's settings are read, before a message goes out.
  void Function()? onSettings;

  /// Runs as a file that goes with a message is looked up, before its answer.
  Future<void> Function()? onFile;
  final questions = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/api/v1/users/user/settings') onSettings?.call();
    if (options.path == '/api/v1/files/map') await onFile?.call();
    if (options.path == '/api/chat/completions') {
      questions.add(((options.data as Map)['user_message'] as Map)['content']);
    }
    return ResponseBody.fromString(
      jsonEncode(switch (options.path) {
        '/api/chat/completions' => {
          'choices': [
            {
              'message': {'content': 'Two.'},
            },
          ],
        },
        _ => {'ui': <String, Object?>{}, 'run_ids': const <String>[]},
      }),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A new temporary chat, as the app shows it: its first message waits for what it goes
/// with before there is a chat.
void main() {
  late AppDatabase db;
  late AppDatabase device;
  late ChatApp app;
  late _Web web;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    final server = FakeOpenWebUiServer(nowEpochSeconds: () => 9000);
    app = ChatApp(
      db,
      device,
      ChatSyncClient(server),
      online: true,
      answering: server,
    );
    web = _Web();
    app.container.read(apiServiceProvider)!.dio.httpClientAdapter = web;
    app.container
      ..listen(temporaryChatEnabledProvider, (_, _) {})
      ..read(temporaryChatEnabledProvider.notifier).set(true);
  });
  tearDown(() async {
    await pumpEventQueue();
    app.container.dispose();
    await db.close();
    await device.close();
  });

  List<ChatMessage> shown() => app.container.read(chatMessagesProvider);

  test('the message after one that was stopped goes out, and both stand in the chat '
      'that it makes', () async {
    Future<void>? next;
    web.onSettings = () {
      if (next != null) return;
      app.container.read(stopGenerationProvider)();
      next = durableSend(app.container, 'second', null);
    };
    await durableSend(app.container, 'hello', null);
    await next;
    await pumpEventQueue();

    check(web.questions).deepEquals(['second']);
    check([for (final message in shown()) message.content])
        .deepEquals(['hello', '', 'second', 'Two.']);
    check(shown().any((message) => message.isStreaming)).isFalse();
    final chat = app.container.read(activeConversationProvider);
    check(chat?.messages.length).equals(4);
  });

  for (final (then, openNext) in <(String, Future<void> Function())>[
    (
      'the next one made the chat',
      () => durableSend(app.container, 'second', null),
    ),
    (
      'another chat was opened',
      () async => app.container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10',
              title: 'Herons',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          ),
    ),
  ]) {
    test('a message that was stopped is no failed one where $then while it still '
        'waited', () async {
      final asked = Completer<void>();
      final told = Completer<void>();
      web.onFile = () {
        asked.complete();
        return told.future;
      };
      late ChatSendPlaceholderHandle first;
      final sending = durableSend(
        app.container,
        'hello',
        ['map'],
        onAssistantPlaceholderCreated: (handle) => first = handle,
      );
      var over = false;
      sending.whenComplete(() => over = true).ignore();
      await asked.future;
      app.container.read(stopGenerationProvider)();
      await openNext();
      await pumpEventQueue();
      final chat = app.container.read(activeConversationProvider);
      check(chat).isNotNull();
      final before = [for (final message in shown()) message.content];

      check(over).isFalse();
      told.complete();
      await sending;
      await pumpEventQueue();
      check(first.failure).isA<ChatCompletionStopped>();
      // The message box gives its words back otherwise.
      check((first.isInChat, first.backInBox)).equals((true, false));
      check([for (final message in shown()) message.content]).deepEquals(before);
      check(shown().where((message) => message.error != null)).isEmpty();
      check(web.questions).not((it) => it.contains('hello'));
      check(app.container.read(activeConversationProvider)?.id).equals(chat!.id);
    });
  }

  test('a message that can\'t go on ends its answer and says so, also in the chat that '
      'another made of the same new one', () async {
    final now = DateTime.utc(2026);
    final rows = [
      ChatMessage(id: 'asked', role: 'user', content: 'late', timestamp: now),
      ChatMessage(
        id: 'answer',
        role: 'assistant',
        content: '',
        timestamp: now,
        isStreaming: true,
      ),
    ];
    app.container.read(chatMessagesProvider.notifier).addMessages(rows);
    final handle = chatSendPlaceholderHandleForTest(
      ref: app.container,
      userMessageId: 'asked',
      assistantMessageId: 'answer',
      owner: null,
    );
    app.container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10',
            title: 'New Chat',
            createdAt: now,
            updatedAt: now,
            messages: rows,
          ),
        );
    await pumpEventQueue();
    recoverFailedChatSend(app.container, ChatSendNotSent('Changed.'), handle);
    check((shown().last.isStreaming, shown().last.error != null))
        .equals((false, true));
  });
}
