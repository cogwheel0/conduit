/// What a LibreChat reply holds as it ends is what its saved copy holds, which the
/// chat is read from a moment later: nothing comes in above its words by then.
library;

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/testing.dart';
import 'package:test/test.dart';

import '../../support/two_kinds_device.dart';

const _question = 'When is high tide?';
const _picture = {
  'file_id': 'f1',
  'filename': 'tide.png',
  'filepath': '/images/u/tide.png',
  'type': 'image/png',
  'width': 640,
  'height': 480,
  'toolCallId': 'c1',
};
const _table = {
  'file_id': 'f2',
  'filename': 'tides.csv',
  'filepath': '/uploads/u/tides.csv',
  'type': 'text/csv',
  'bytes': 12,
  'toolCallId': 'c1',
};

void main() {
  for (final (what, told, saved, files) in [
    (
      'the files its tools made',
      // The table is told of again, once it can be shown.
      [
        {..._table, 'bytes': null},
        _picture,
        _table,
      ],
      {
        'content': [
          {'type': 'text', 'text': 'Here it is.'},
        ],
        'attachments': [_picture, _table],
      },
      ['tide.png', 'tides.csv'],
    ),
    (
      'the files of an answer without a word, which only its end tells of',
      const <Map<String, Object?>>[],
      {
        'content': const <Object?>[],
        'attachments': [_picture, _table],
      },
      ['tide.png', 'tides.csv'],
    ),
    (
      'an error alone, and not its text as words',
      const <Map<String, Object?>>[],
      {'error': true, 'text': '{"type":"token_balance","balance":0}'},
      const <String>[],
    ),
  ]) {
    test(what, () async {
      final device = await TwoKindsDevice.open();
      addTearDown(device.close);
      final server = device.libreChat;
      final chat = ScriptedLibreChat(server);
      final process = await device.start(save: ['owui']);
      final app = process.container;
      final account = await device.addLibreChat(process);
      await process.opened();
      await process.switcher.useLibreChat(account.id);
      app
          .read(selectedModelProvider.notifier)
          .set(
            libreChatCatalog(
              startupConfig: const {},
              endpoints: const {
                'Ollama': {'order': 1, 'type': 'custom'},
              },
              models: const {
                'Ollama': ['llama3.2'],
              },
            ).single,
          );
      final ended = <ChatMessage>[];
      app.listen(chatMessagesProvider, (_, messages) {
        final last = messages.lastOrNull;
        if (last?.role == 'assistant' && !last!.isStreaming) ended.add(last);
      });

      final opened = chat.nextStream;
      final send = sendMessageWithContainer(app, _question, null);
      await opened;
      chat.created('u-srv', _question);
      final says = (saved['content'] as List?)?.isNotEmpty ?? false;
      if (says) chat.text('a-srv', 'Here it is.');
      for (final attachment in told) {
        chat.emit({
          'event': 'attachment',
          'data': {...attachment, 'messageId': 'a-srv'},
        });
      }
      await pumpEventQueue();
      if (told.isNotEmpty) {
        final written = app.read(chatMessagesProvider).last;
        expect(written.isStreaming, isTrue);
        expect(written.files, hasLength(files.length));
      }
      final reply = {
        'messageId': 'a-srv',
        'parentMessageId': 'u-srv',
        'isCreatedByUser': false,
        'text': '',
        'createdAt': '2026-10-18T10:00:05.000Z',
        ...saved,
      };
      server.addConversation(
        'conv-new',
        title: 'Tides',
        messageList: [
          {
            'messageId': 'u-srv',
            'parentMessageId': '00000000-0000-0000-0000-000000000000',
            'isCreatedByUser': true,
            'text': _question,
            'createdAt': '2026-10-18T10:00:00.000Z',
          },
          reply,
        ],
      );
      chat
        ..emit({'final': true, 'responseMessage': reply})
        ..end();
      await send;
      await app.read(primarySyncProvider).requestPull(reason: 'resume');
      await pumpEventQueue();
      final database = app.read(libreChatDatabaseProvider)!;
      expect(await database.messagesDao.getForChat('conv-new'), hasLength(2));

      for (final answer in [ended.first, app.read(chatMessagesProvider).last]) {
        expect([for (final file in answer.files ?? []) file['name']], files);
        expect(answer.content, says ? 'Here it is.' : '');
        expect(answer.error == null, files.isNotEmpty);
      }
    });
  }
}
