/// A chat with half an answer, opened on a phone after the app was started again
/// while LibreChat wrote it.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/two_kinds_device.dart';

void main() {
  late TwoKindsDevice device;
  late ProviderContainer app;
  late ScriptedLibreChat chat;
  late FutureOr<Map<String, Object?>> Function() status;
  var asked = 0;

  void stored(String answer, {bool half = false}) =>
      device.libreChat.addConversation(
        'conv-live',
        title: 'Tides',
        messageList: [
          {
            'messageId': 'u-live',
            'parentMessageId': '00000000-0000-0000-0000-000000000000',
            'isCreatedByUser': true,
            'text': 'When is low tide?',
            'createdAt': '2026-12-01T10:00:00.000Z',
          },
          {
            'messageId': 'a-live',
            'parentMessageId': 'u-live',
            'isCreatedByUser': false,
            'text': '',
            'content': [
              {'type': 'text', 'text': answer},
            ],
            'unfinished': half,
            'createdAt': '2026-12-01T10:00:05.000Z',
          },
        ],
      );

  setUp(() async {
    device = await TwoKindsDevice.open();
    addTearDown(device.close);
    chat = ScriptedLibreChat(device.libreChat);
    asked = 0;
    status = () => {'active': true, 'createdAt': 77};
    device.libreChat.on('GET', '/api/agents/chat/status/conv-live', (_, _) async {
      asked++;
      return FakeLibreChatResponse.json(await status());
    });
    stored('At noon', half: true);
    final before = await device.start(save: ['owui']);
    final account = await device.addLibreChat(before);
    await before.opened();
    await before.switcher.useLibreChat(account.id);
    await _reaches(before.container, libreChatStreamClientProvider, _there);
    await before.container.read(libreChatSyncEngineProvider)!
        .pullChat('conv-live');
    before.container.dispose();
    app = (await device.start()).container;
  });

  Future<Conversation> loaded() =>
      app.refresh(loadConversationProvider('conv-live').future);

  void open(Conversation conversation) =>
      app.read(activeConversationProvider.notifier).set(conversation);

  String answer() => [
    for (final message in app.read(chatMessagesProvider))
      if (message.role == 'assistant')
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

  for (final drawn in [true, false]) {
    test('goes on being written in it, opened '
        '${drawn ? 'from the list' : 'before its page is drawn'}', () async {
      await _reaches(app, libreChatStreamClientProvider, _there);
      if (drawn) app.listen(chatMessagesProvider, (_, _) {});
      open(await loaded());
      if (!drawn) app.listen(chatMessagesProvider, (_, _) {});
      final followed = chat.nextStream;
      await followed;
      chat
        ..emit({
          'sync': true,
          'resumeState': {
            'responseMessageId': 'a-live',
            'aggregatedContent': [
              {'type': 'text', 'text': 'At noon'},
            ],
          },
        })
        ..text('a-live', ' and at');
      await shows('… At noon and at');
      stored('At noon and at midnight.');
      chat.finish('a-live', 'At noon and at midnight.');
      await shows('At noon and at midnight.');
    });
  }

  test('is there whole, once, where it ends as the server is asked about it',
      () async {
    app.listen(chatMessagesProvider, (_, _) {});
    await _reaches(app, libreChatStreamClientProvider, _there);
    status = () async {
      // Opening the chat reads it from the server as well: that is over.
      await pumpEventQueue();
      stored('At noon and at midnight.');
      return {'active': false};
    };
    open(await loaded());
    await shows('At noon and at midnight.');
    check(asked).equals(1);
  });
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
