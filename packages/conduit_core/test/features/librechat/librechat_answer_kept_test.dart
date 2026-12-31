/// The first answer of a new LibreChat chat, which is stored nowhere on this
/// device before the read after its end: what is on screen stays when that read
/// fails, and the next pull stores it.
library;

import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/scripted_librechat_chat.dart';
import '../../support/two_kinds_device.dart';

const _question = 'Which beans first?';
const _answer = 'Runner beans.';

Future<void> _until<T>(
  ProviderContainer app,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = app.listen(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}

void main() {
  for (final path in ['/api/convos/conv-new', '/api/messages/conv-new']) {
    test('$path fails: the answer stays, and is stored later', () async {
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
      app.listen(chatMessagesProvider, (_, _) {});

      final opened = chat.nextStream;
      final send = sendMessageWithContainer(app, _question, null);
      await opened;
      chat
        ..created('u-srv', _question)
        ..text('a-srv', _answer);
      Map<String, dynamic> message(String id, String text, String? asked) => {
        'messageId': id,
        'parentMessageId': asked ?? '00000000-0000-0000-0000-000000000000',
        'isCreatedByUser': asked == null,
        'text': text,
        if (asked != null)
          'content': [
            {'type': 'text', 'text': text},
          ],
        'createdAt': '2026-10-18T10:00:0${asked == null ? 0 : 5}.000Z',
      };
      server.addConversation(
        'conv-new',
        title: 'Beans',
        messageList: [
          message('u-srv', _question, null),
          message('a-srv', _answer, 'u-srv'),
        ],
      );
      var away = true;
      final refused = Completer<void>();
      server.beforeAnswer = (request) async {
        if (!away || request.uri.path != path) return;
        if (!refused.isCompleted) refused.complete();
        throw DioException.connectionError(
          requestOptions: RequestOptions(path: path),
          reason: 'refused',
        );
      };
      chat.finish('a-srv', _answer);
      await send;
      await refused.future;
      await pumpEventQueue();

      final database = app.read(libreChatDatabaseProvider)!;
      List<(String, String, bool)> shown() => [
        for (final m in app.read(chatMessagesProvider))
          (m.role, m.content, m.isStreaming),
      ];
      const kept = [('user', _question, false), ('assistant', _answer, false)];
      expect(shown(), kept);
      expect(app.read(activeConversationProvider)?.id, 'conv-new');
      expect(await database.messagesDao.getForChat('conv-new'), isEmpty);

      // The app is in front again, or the network is back.
      away = false;
      await app.read(primarySyncProvider).requestPull(reason: 'resume');
      expect(await database.messagesDao.getForChat('conv-new'), hasLength(2));
      await _until(
        app,
        chatMessagesProvider,
        (messages) => messages.length == 2,
      );
      expect(shown(), kept);
    });
  }
}
