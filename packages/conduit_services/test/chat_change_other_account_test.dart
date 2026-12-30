@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

const _chat = 'chat-larder';

/// A change of a chat whose account changes as the server takes it: what it
/// reads after is for the account that asked, or not read at all.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late ChatsService chats;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('chat-change');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui
      ..models = const <String>['kettle-model']
      ..chats.seed(_chat, userId: 'user-ada', title: 'Larder');
    // Old beside another, so no sync reads it again by itself.
    owui.chats
      ..seed('chat-new', userId: 'user-ada')
      ..stored[_chat]!['updated_at'] = 1700000000;
    // A prompt as older versions kept it, which Chat Settings clears there.
    (owui.chats.stored[_chat]!['chat'] as Map)['system'] = 'Be brief.';
    final events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final certified = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, server) {
        if (server != null && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
    await runtime.container
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'test');
    chats = ChatsService(runtime.container, events: events);
    addTearDown(chats.dispose);
    expect((await chats.get(_chat))!.summary.title, 'Larder');
  });

  /// Completes once the write of [changesAt] is with the server.
  late Completer<void> came;

  /// Another session is in charge from the moment the server has [write].
  /// The requests from then on.
  List<String> changesAt(String write) {
    final after = <String>[];
    came = Completer<void>();
    var changed = false;
    owui.onRequest = (request) {
      if (changed) after.add(request);
      if (changed || request != write) return;
      changed = true;
      came.complete();
      runtime.container
        ..invalidate(openWebUiAuthSessionEpochProvider)
        ..read(openWebUiAuthSessionEpochProvider);
    };
    addTearDown(() => expect(changed, isTrue, reason: '$write never came'));
    return after;
  }

  for (final (settings, prompt) in [(false, 'Answer in Danish.'), (true, '')]) {
    test('a prompt saved ${settings ? 'as Chat Settings does' : 'as before'} '
        'is answered without the chat, which is not read again', () async {
      if (settings) chats.chatSettings = ChatSettingsService(runtime.container);
      final after = changesAt('POST /api/v1/chats/$_chat');
      ChatDetail? chat;
      try {
        chat = await chats.setSystemPrompt(
          ChatSystemPrompt(chatId: _chat, prompt: prompt),
        );
      } on RpcError catch (error) {
        expect(error.args['reason'], 'account');
      }
      expect(chat, isNull);
      expect(after, isNot(contains('GET /api/v1/chats/$_chat')));
    });
  }

  for (final (what, write, change)
      in <(String, String, Future<Object?> Function())>[
        (
          'moved to a folder',
          'POST /api/v1/chats/$_chat/folder',
          () => chats.move(const MoveChat(chatId: _chat, folderId: 'jars')),
        ),
        (
          'moved with others',
          'POST /api/v1/chats/$_chat/folder',
          () => chats.bulk(
            const BulkChats(
              chatIds: [_chat],
              action: BulkChatAction.move,
              folderId: 'jars',
            ),
          ),
        ),
        (
          'shared',
          'POST /api/v1/chats/$_chat/share',
          () => chats.share(const ShareChat(id: _chat)),
        ),
        (
          'no longer shared',
          'DELETE /api/v1/chats/$_chat/share',
          () => chats.unshare(_chat),
        ),
      ]) {
    test('a chat $what is not read again under the next account', () async {
      final after = changesAt(write);
      try {
        await change();
      } on RpcError catch (error) {
        expect(error.args['reason'], 'account');
      }
      // A move is sent behind the answer.
      await came.future;
      await pumpEventQueue();
      expect(after, isNot(contains('GET /api/v1/chats/$_chat')));
    });
  }
}
