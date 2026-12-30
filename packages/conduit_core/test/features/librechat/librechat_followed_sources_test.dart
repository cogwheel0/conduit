/// The sources of a LibreChat reply while it is written. LibreChat's snapshot of a
/// running reply, which picks it up again, has its words, not what its tools found.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/riverpod.dart';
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

Map<String, dynamic> _reply(String text, List<Map<String, dynamic>> found) => {
  'messageId': 'a-live',
  'parentMessageId': 'u-live',
  'isCreatedByUser': false,
  'text': '',
  'content': [
    {'type': 'text', 'text': text},
  ],
  'attachments': found,
  'createdAt': '2026-10-18T10:00:05.000Z',
};

/// A chat whose reply is being written as it is opened, [saved] of it so far.
final class _Running {
  _Running._(this.server, this.app) : chat = ScriptedLibreChat(server);

  static Future<_Running> open({Map<String, dynamic>? saved}) async {
    final device = await TwoKindsDevice.open();
    addTearDown(device.close);
    final process = await device.start(save: ['owui']);
    final it = _Running._(device.libreChat, process.container);
    it
      ..stores(saved)
      ..server.on(
        'GET',
        '/api/agents/chat/status/conv-live',
        (_, _) => FakeLibreChatResponse.json({'active': true, 'createdAt': 77}),
      );
    final account = await device.addLibreChat(process);
    await process.opened();
    await process.switcher.useLibreChat(account.id);
    it.app
      ..listen(chatMessagesProvider, (_, _) => it._look())
      ..listen(streamingContentProvider, (_, _) => it._look());
    final opened = it.chat.nextStream;
    it.app.read(activeConversationProvider.notifier).set(await it.loaded());
    await opened;
    return it;
  }

  final FakeLibreChatServer server;
  final ProviderContainer app;
  final ScriptedLibreChat chat;

  /// Every state of the reply the page draws: its words, its sources, and
  /// whether it is still written.
  final shown = <(String, List<String?>, bool)>[];
  final _looks = StreamController<void>.broadcast(sync: true);

  void stores(Map<String, dynamic>? reply) => server.addConversation(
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
      ?reply,
    ],
  );

  Future<Conversation> loaded() =>
      app.refresh(loadConversationProvider('conv-live').future);

  void _look() {
    final reply = app.read(chatMessagesProvider).lastOrNull;
    if (reply?.id != 'a-live') return;
    shown.add((
      reply!.isStreaming
          ? app.read(streamingContentProvider) ?? reply.content
          : reply.content,
      [for (final source in reply.sources) source.title],
      reply.isStreaming,
    ));
    _looks.add(null);
  }

  /// Completes once the last state is [ok].
  Future<void> until(bool Function((String, List<String?>, bool)) ok) async {
    while (shown.isEmpty || !ok(shown.last)) {
      await _looks.stream.first;
    }
  }

  void found(Map<String, dynamic> attachment) =>
      chat.emit({'event': 'attachment', 'data': attachment});

  void pickedUp(String text) => chat.emit({
    'sync': true,
    'resumeState': {
      'responseMessageId': 'a-live',
      'userMessage': {'messageId': 'u-live', 'text': 'When is low tide?'},
      'aggregatedContent': [
        {'type': 'text', 'text': text},
      ],
    },
  });

  Future<void> ends(Map<String, dynamic> reply) {
    final ended = until((state) => !state.$3);
    chat.emit({'final': true, 'responseMessage': reply});
    return ended;
  }
}

void main() {
  for (final (what, found, titles) in [
    ('nothing found since', null, ['Tides']),
    ('another found since', _search(1, 'Harbour'), ['Tides', 'Harbour']),
  ]) {
    test('those of the saved copy and their numbers stay in a reply picked up '
        'again, $what', () async {
      const saved = 'At noon\ue202turn0search0, and';
      const more = ' every day\ue202turn1search0.';
      final reply = await _Running.open(
        saved: _reply(saved, [_search(0, 'Tides')]),
      );
      reply.pickedUp(saved);
      if (found != null) reply.found(found);
      reply.chat.text('a-live', more);
      await reply.until((state) => state.$1.contains('every day'));
      // A connection that ends without the saved reply.
      reply.server.beforeAnswer = (_) => Completer<void>().future;
      await reply.ends({'messageId': 'a-live'});

      for (final (words, sources, _) in reply.shown) {
        check(words).startsWith('At noon [1]');
        check(sources.take(1)).deepEquals(['Tides']);
      }
      final (words, sources, _) = reply.shown.last;
      check(words)
          .equals('At noon [1], and every day${found == null ? '' : ' [2]'}.');
      check(sources).deepEquals(titles);
    });
  }

  test('a snapshot that cites another source, as many as before, has that one '
      'at once', () async {
    final reply = await _Running.open();
    reply
      ..found(_search(0, 'Tides'))
      ..found(_search(1, 'Harbour'))
      ..chat.text('a-live', 'At noon\ue202turn0search0, perhaps');
    await reply.until((state) => state.$1.endsWith('perhaps'));
    check(reply.shown.last.$2).deepEquals(['Tides']);
    reply.pickedUp('At six\ue202turn1search0, surely');
    await reply.until((state) => state.$1.endsWith('surely'));
    await pumpEventQueue();
    check(reply.shown.last)
        .has((it) => it.$1, 'words')
        .equals('At six [1], surely');
    check(reply.shown.last.$2).deepEquals(['Harbour']);
    check(reply.shown.last.$3).isTrue();
  });

  test('a reply ends with the words it was written with', () async {
    final reply = await _Running.open();
    reply
      ..found(_search(0, 'Tides'))
      ..chat.text('a-live', 'At noon')
      ..chat.text('a-live', '\ue202turn0search0, every day.');
    await reply.until((state) => state.$1.endsWith('day.'));
    final written = reply.shown.last;
    final saved = _reply('At noon\ue202turn0search0, every day.', [
      _search(0, 'Tides'),
    ]);
    reply.stores(saved);
    await reply.ends(saved);
    await reply.app.read(primarySyncProvider).requestPull(reason: 'resume');
    final stored = (await reply.loaded()).messages.last;
    check(stored.content).equals('At noon [1], every day.');
    check(written.$1).equals(stored.content);
    check(written.$2).deepEquals(['Tides']);
    check(reply.shown.last.$1).equals(stored.content);
  });
}
