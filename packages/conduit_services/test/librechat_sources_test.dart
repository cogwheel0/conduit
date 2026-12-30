@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/window.dart';

/// The sources a LibreChat reply cites have their numbers while it is written:
/// put in once it has ended, they move the words it is read by.
void main() {
  test('a reply ends with the words it was written with', () async {
    final temporary = Directory.systemTemp.createTempSync('librechat-sources');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final server = await FakeLibreChatChat.start();
    addTearDown(server.close);
    server.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    final events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    await LibreChatService(
      runtime.container,
      events: events,
      accounts: accounts,
    ).signIn(
      LibreChatSignIn(
        url: server.url,
        email: 'avery@example.com',
        password: 'pw-avery',
      ),
    );
    await readSettled(runtime.container, libreChatModelCatalogProvider.future);
    final turns = TurnsService(
      runtime.container,
      events,
      uiRequests: UiRequestsService(events),
    );
    addTearDown(turns.dispose);
    final chats = ChatsService(runtime.container, events: events);
    addTearDown(chats.dispose);

    String words(List<MessageBlockDto> blocks) =>
        [for (final block in blocks) ?block.markdown].join();
    final written = <String>[];
    final shown = Completer<void>();
    final ended = Completer<void>();
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnBlocks) {
        written.add(words(TurnBlocks.fromJson(envelope.payload).blocks));
        if (written.last.endsWith('day.') && !shown.isCompleted) {
          shown.complete();
        }
      }
      if (envelope.event == ConduitEvents.turnCompleted) ended.complete();
    });

    final sending = turns.send(
      const SendTurn(model: FakeLibreChatChat.model, text: 'When is low tide?'),
    );
    await server.streamOpened;
    final search = {
      'type': 'web_search',
      'web_search': {
        'turn': 0,
        'organic': [
          {'title': 'Tides', 'link': 'https://tides.example'},
        ],
      },
    };
    server
      ..created('question', 'When is low tide?')
      ..found(search)
      ..text('answer', 'At noon');
    final chat = (await sending).chatId;
    subscribeWindow(events, turns, 'window', [chat]);
    server.text('answer', '\ue202turn0search0, every day.');
    await shown.future;

    const said = 'At noon\ue202turn0search0, every day.';
    final reply = {
      'messageId': 'answer',
      'parentMessageId': 'question',
      'isCreatedByUser': false,
      'text': '',
      'content': [
        {'type': 'text', 'text': said},
      ],
      'attachments': [search],
    };
    server.fake.addConversation(
      chat,
      messageList: [
        {
          'messageId': 'question',
          'parentMessageId': '00000000-0000-0000-0000-000000000000',
          'isCreatedByUser': true,
          'text': 'When is low tide?',
        },
        reply,
      ],
    );
    final beforeTheEnd = written.last;
    server.finished(reply);
    await ended.future;
    await turns.settled(chat);

    final stored = words((await chats.get(chat))!.messages.last.blocks);
    check(stored).contains('[1]');
    check(beforeTheEnd).equals(stored);
    check(written.last).equals(stored);
  });
}
