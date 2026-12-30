/// A reply picked up again while it is written, whose saved row has sources:
/// LibreChat's snapshot of a running reply has its words, not what its tools
/// found.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:test/test.dart';

import '../../support/scripted_librechat_chat.dart';
import '../../support/two_kinds_device.dart';

Map<String, dynamic> _search(int turn, String title) => {
  'type': 'web_search',
  'web_search': {
    'turn': turn,
    'organic': [
      {'title': title, 'link': 'https://${title.toLowerCase()}.example'},
    ],
  },
};

void main() {
  for (final (what, found, titles) in [
    ('nothing found since', null, ['Tides']),
    ('another found since', _search(1, 'Harbour'), ['Tides', 'Harbour']),
  ]) {
    test('its sources and their numbers stay, $what', () async {
      final device = await TwoKindsDevice.open();
      addTearDown(device.close);
      final server = device.libreChat;
      final chat = ScriptedLibreChat(server);
      const saved = 'At noon\ue202turn0search0, and';
      const more = '$saved every day\ue202turn1search0.';
      server
        ..addConversation(
          'conv-live',
          title: 'Tides',
          messageList: [
            {
              'messageId': 'u-live',
              'parentMessageId': '00000000-0000-0000-0000-000000000000',
              'isCreatedByUser': true,
              'text': 'When is low tide?',
              'createdAt': '2026-10-18T10:00:00.000Z',
            },
            {
              'messageId': 'a-live',
              'parentMessageId': 'u-live',
              'isCreatedByUser': false,
              'text': '',
              'content': [
                {'type': 'text', 'text': saved},
              ],
              'attachments': [_search(0, 'Tides')],
              'createdAt': '2026-10-18T10:00:05.000Z',
            },
          ],
        )
        ..on(
          'GET',
          '/api/agents/chat/status/conv-live',
          (_, _) =>
              FakeLibreChatResponse.json({'active': true, 'createdAt': 77}),
        );
      final process = await device.start(save: ['owui']);
      final app = process.container;
      final account = await device.addLibreChat(process);
      await process.opened();
      await process.switcher.useLibreChat(account.id);

      // Every state of the reply the page draws.
      final shown = <(String, List<String?>)>[];
      final written = Completer<void>();
      final ended = Completer<void>();
      void look() {
        final reply = app.read(chatMessagesProvider).lastOrNull;
        if (reply?.id != 'a-live') return;
        final words = reply!.isStreaming
            ? app.read(streamingContentProvider) ?? reply.content
            : reply.content;
        shown.add((words, [for (final s in reply.sources) s.title]));
        if (words.contains('every day') && !written.isCompleted) {
          written.complete();
        }
        if (written.isCompleted && !reply.isStreaming && !ended.isCompleted) {
          ended.complete();
        }
      }

      app
        ..listen(chatMessagesProvider, (_, _) => look())
        ..listen(streamingContentProvider, (_, _) => look());
      final opened = chat.nextStream;
      app
          .read(activeConversationProvider.notifier)
          .set(await app.read(loadConversationProvider('conv-live').future));
      await opened;
      chat.emit({
        'sync': true,
        'resumeState': {
          'responseMessageId': 'a-live',
          'userMessage': {'messageId': 'u-live', 'text': 'When is low tide?'},
          'aggregatedContent': [
            {'type': 'text', 'text': saved},
          ],
        },
      });
      if (found != null) chat.emit({'event': 'attachment', 'data': found});
      chat.text('a-live', more.substring(saved.length));
      await written.future;
      // A connection that ends without the saved reply.
      server.beforeAnswer = (_) => Completer<void>().future;
      chat.emit({
        'final': true,
        'responseMessage': {'messageId': 'a-live'},
      });
      await ended.future;

      check(shown).isNotEmpty();
      for (final (words, sources) in shown) {
        check(words).startsWith('At noon [1]');
        check(sources.take(1)).deepEquals(['Tides']);
      }
      check(shown.last).equals((
        'At noon [1], and every day${found == null ? '' : ' [2]'}.',
        shown.last.$2,
      ));
      check(shown.last.$2).deepEquals(titles);
    });
  }
}
