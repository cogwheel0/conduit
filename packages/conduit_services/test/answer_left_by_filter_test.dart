/// An answer that the server's filter changed once it had ended, on a server
/// that is asked for its filters (before 0.9) and leaves it to the client to save
/// what they left.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, durableSend;
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

const _chat = 'chat-tide';
const _said = 'Low tide is at noon. Ask Wren at the pier.';

/// Completes once [ready] holds, looked at whenever [container] tells of the chat.
Future<void> _until(ProviderContainer container, bool Function() ready) {
  final done = Completer<void>();
  final watch = container.listen(chatMessagesProvider, (_, _) {
    if (ready() && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  return done.future.whenComplete(watch.close);
}

void main() {
  const left = 'Low tide is at noon.';
  for (final (what, left, edited) in [
    ('fewer words', left, null),
    ('other words', 'Low tide is at noon. Ask … at the pier.', null),
    ('another beginning', 'Ebb: noon. Ask Wren.', null),
    ('edited elsewhere while the filter ran', left, 'At noon, says Wren.'),
    ('longer by then', left, '$_said Or ask Ada.'),
  ]) {
    test('${edited == null ? 'stays as the filter left it' : 'is left alone'}, '
        'here and on the server: $what', () async {
      final folder = Directory.systemTemp.createTempSync('answer-filter');
      addTearDown(() => folder.deleteSync(recursive: true));
      final runtime = await startTestCore(folder);
      addTearDown(runtime.dispose);
      final container = runtime.container;
      final owui = await FakeOwuiAuthServer.start(
        users: const {
          'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        },
      );
      addTearDown(owui.close);
      owui
        ..version = '0.8.12'
        ..models = const ['harbor-model'];
      owui.chats
        ..answer = _said
        ..filterLeaves = left
        ..seed(_chat, userId: 'user-ada');
      final accounts = AccountsService(container, events: EventBus());
      addTearDown(accounts.dispose);
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Marsh', url: owui.url),
          force: true,
        ),
      );
      final auth = AuthService(container);
      addTearDown(auth.dispose);
      final opened = Completer<AppDatabase>();
      container.listen(appDatabaseProvider, (_, database) {
        if (database != null && !opened.isCompleted) opened.complete(database);
      }, fireImmediately: true);
      await auth.loginWithApiKey(
        ApiKeyLogin(apiKey: owui.sessionFor('ada@example.com')),
      );
      final database = await opened.future;
      await container.read(modelsProvider.future);
      container
          .read(activeConversationProvider.notifier)
          .set(await loadConversationOnce(container, _chat));
      container
          .read(selectedModelProvider.notifier)
          .set(const Model(id: 'harbor-model', name: 'Harbor'));

      Map<String, dynamic> there() =>
          ((((owui.chats.stored[_chat]!['chat'] as Map)['history']
                      as Map)['messages'])
                  as Map)
              .values
              .cast<Map<String, dynamic>>()
              .lastWhere((message) => message['role'] == 'assistant');
      final saved = owui.chats.storedAs(
        () => switch (owui.chats.stored[_chat]?['chat']) {
          {'history': {'messages': final Map<Object?, Object?> messages}} =>
            messages.values.any((m) => m is Map && m['content'] == left),
          _ => false,
        },
      );
      if (edited != null) owui.chats.holdFilter = Completer<void>();
      final sent = durableSend(container, 'When is low tide?', null);
      if (edited != null) {
        await owui.chats.filterAsked.future;
        there()['content'] = edited;
        final row = owui.chats.stored[_chat]!;
        row['updated_at'] = (row['updated_at'] as int) + 5;
        owui.chats.holdFilter!.complete();
        await sent;
        await _until(
          container,
          () => container.read(chatMessagesProvider).lastOrNull?.content == edited,
        );
        await container
            .read(syncEngineProvider.notifier)
            .requestPull(reason: 'test');
        check(there()['content']).equals(edited);
        check(there()['originalContent']).isNull();
        final kept = (await database.messagesDao.getForChat(
          _chat,
        )).lastWhere((message) => message.role == 'assistant');
        check(kept.content).equals(edited);
        check(container.read(chatMessagesProvider).last.content).equals(edited);
        return;
      }
      await sent;
      await _until(
        container,
        () => container.read(chatMessagesProvider).lastOrNull?.content == left,
      );
      await saved;
      check(there()['originalContent']).equals(_said);

      // A copy from while the answer was still being saved is older than what
      // the filter left, which it does not take from the page.
      final page = container.read(chatMessagesProvider.notifier);
      final shown = container.read(chatMessagesProvider);
      page.leftByOutlet[shown.last.id] = (before: _said, left: left);
      final open = container.read(activeConversationProvider)!;
      container
          .read(activeConversationProvider.notifier)
          .set(
            open.copyWith(
              messages: [
                ...shown.take(shown.length - 1),
                shown.last.copyWith(content: 'Low tide', metadata: null),
              ],
            ),
          );
      check(container.read(chatMessagesProvider).last.content).equals(left);

      // What the server has is read again, and changes nothing.
      await container
          .read(syncEngineProvider.notifier)
          .requestPull(reason: 'test');
      check(container.read(chatMessagesProvider).last.content).equals(left);
      final row = (await database.messagesDao.getForChat(
        _chat,
      )).lastWhere((message) => message.role == 'assistant');
      check(row.content).equals(left);
      check((jsonDecode(row.payload) as Map)['originalContent']).equals(_said);
    });
  }
}
