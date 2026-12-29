@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

/// Open WebUI's markup for a picked model or skill means nothing to a Direct
/// provider: it is sent the names as they were typed.
void main() {
  test('a model and a skill named to a Direct model are sent and stored as '
      'their names', () async {
    final temporary = Directory.systemTemp.createTempSync('plain-names');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    final turns = TurnsService(runtime.container, EventBus());
    addTearDown(turns.dispose);
    final stored = runtime.container
        .read(directRunRegistryProvider)
        .completions;

    const text = r'Is @Tide right, and $Tidy?';
    final ended = stored.first;
    final sent = await turns.send(
      SendTurn(
        model: DirectModelId.encode(
          saved.connections.single.id,
          'scripted-model',
        ),
        text: text,
        mentions: const [
          ComposerMentionDto(start: 3, end: 8, id: 'tide', label: 'Tide'),
          ComposerMentionDto(
            start: 20,
            end: 25,
            id: 'sk1',
            label: 'Tidy',
            kind: MentionKind.skill,
          ),
        ],
      ),
    );
    await ended;

    check(provider.requests.first.last['content']).equals(text);
    final chat = await readStoredConversation(runtime.container, sent.chatId);
    check(
      chat!.messages.firstWhere((m) => m.role == 'user').content,
    ).equals(text);

    // Markup from before is drawn as the name, and stays what it is.
    const marked = 'And <@M:tide|Tide> now?';
    final again = stored.first;
    await turns.send(SendTurn(chatId: sent.chatId, text: marked));
    await again;
    final chats = ChatsService(runtime.container);
    final shown = await chats.get(sent.chatId);
    expect(
      [
        for (final m in shown!.messages)
          if (m.role == 'user') (m.content, m.shownText),
      ],
      [(text, null), (marked, 'And @Tide now?')],
    );
    expect(
      [
        for (final node in (await chats.tree(sent.chatId)).nodes)
          if (node.role == 'user') node.preview,
      ],
      unorderedEquals([text, 'And @Tide now?']),
    );

    // So is the chat it begins named.
    final begun = stored.first;
    final other = await turns.send(
      SendTurn(
        model: DirectModelId.encode(
          saved.connections.single.id,
          'scripted-model',
        ),
        text: marked,
      ),
    );
    await begun;
    expect((await chats.get(other.chatId))!.summary.title, 'And @Tide now?');

    // A temporary chat has no title but its first message.
    final kept = TemporaryChats()
      ..append(
        'local:tide',
        ChatMessage(
          id: 'q',
          role: 'user',
          content: marked,
          timestamp: DateTime.utc(2026),
        ),
      );
    final windows = ChatsService(runtime.container, temporary: kept);
    expect((await windows.get('local:tide'))!.summary.title, 'And @Tide now?');
  });
}
