@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A shared chat's link (`/s/{id}`): shown read-only when its server is the
/// account in charge's, cloned into the account's own chats on request; for
/// any other server, nothing is fetched.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('shared-links');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['kiln-model'];
    final events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(runtime.container, events: events, pause: (_) async {})
      ..turns = turns;
    addTearDown(chats.dispose);
  });

  Future<void> signIn({
    String email = 'ada@example.com',
    String password = 'pw-ada',
  }) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
    );
    final id = (await accounts.list()).activeAccountId!;
    final done = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !done.isCompleted) done.complete();
      },
      fireImmediately: true,
    );
    await done.future;
    watch.close();
  }

  /// A chat Bob shared, as Open WebUI's `/chats/share/{id}` answers it.
  void shareOf(String shareId) {
    owui.chats.shares[shareId] = <String, dynamic>{
      'id': shareId,
      'user_id': 'user-bob',
      'title': 'Pond liner sizes',
      'chat': <String, dynamic>{
        'id': shareId,
        'title': 'Pond liner sizes',
        'models': <String>['kiln-model'],
        'history': <String, dynamic>{
          'currentId': 'pond-a',
          'messages': <String, dynamic>{
            'pond-q': <String, dynamic>{
              'id': 'pond-q',
              'parentId': null,
              'childrenIds': <String>['pond-a'],
              'role': 'user',
              'content': 'How big a liner for a 2 m pond?',
              'timestamp': 1764000000,
            },
            'pond-a': <String, dynamic>{
              'id': 'pond-a',
              'parentId': 'pond-q',
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': 'About 3.5 m square.',
              'model': 'kiln-model',
              'done': true,
              'timestamp': 1764000001,
            },
          },
        },
        'messages': <Object>[],
        'timestamp': 1764000001000,
      },
      'created_at': 1764000000,
      'updated_at': 1764000001,
      'share_id': shareId,
      'archived': false,
      'pinned': false,
      'meta': <String, dynamic>{},
      'folder_id': null,
      'write_access': false,
    };
  }

  test(
    'a link on the server in use opens read-only; Clone copies it',
    () async {
      await signIn();
      shareOf('pond-7');

      final opened = await chats.openShared(
        SharedLinkRef(url: '${owui.url}/s/pond-7'),
      );
      expect(opened.outcome, SharedLinkOutcome.opened);
      final shown = (await chats.get(opened.chatId!))!;
      expect(shown.readOnly, isTrue);
      expect(shown.summary.title, 'Pond liner sizes');
      expect(
        [for (final m in shown.messages) m.content],
        ['How big a liner for a 2 m pond?', 'About 3.5 m square.'],
      );
      expect(shown.sharedLink?.canClone, isTrue);
      expect(
        (await chats.list()).chats.map((c) => c.id),
        isNot(contains(opened.chatId)),
      );

      final copy = await chats.cloneShared(opened.chatId!);
      final stored = owui.chats.stored[copy.chatId]!;
      expect(stored['user_id'], 'user-ada');
      expect(stored['title'], 'Clone of Pond liner sizes');
      final mine = (await chats.get(copy.chatId))!;
      expect(mine.readOnly, isFalse);
      expect(mine.messages.last.content, 'About 3.5 m square.');
    },
  );

  test('a link to a server no account is on fetches nothing', () async {
    await signIn();
    shareOf('pond-7');

    final opened = await chats.openShared(
      const SharedLinkRef(url: 'https://glaze.example.invalid/s/pond-7'),
    );

    expect(opened.outcome, SharedLinkOutcome.noAccount);
    expect(opened.server, 'glaze.example.invalid');
    expect(opened.chatId, isNull);
    expect(owui.chats.shareReads, isEmpty);
  });

  test('a share the account may not read is not found', () async {
    await signIn();

    await expectLater(
      chats.openShared(SharedLinkRef(url: '${owui.url}/s/gone-1')),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
  });

  test(
    "the account's own chat, which its share continues, opens as itself",
    () async {
      await signIn();
      shareOf('live-1');
      owui.chats.shares['live-1']!
        ..['id'] = 'chat-glaze'
        ..['write_access'] = true;

      final opened = await chats.openShared(
        SharedLinkRef(url: '${owui.url}/s/live-1'),
      );

      expect(opened.outcome, SharedLinkOutcome.ownChat);
      expect(opened.chatId, 'chat-glaze');
    },
  );

  test("a link to another account's server names that account, and a "
      'shared chat is gone once another account is in charge', () async {
    await signIn();
    shareOf('pond-7');
    final opened = await chats.openShared(
      SharedLinkRef(url: '${owui.url}/s/pond-7'),
    );
    final first = (await accounts.list()).activeAccountId!;

    final other = await FakeOwuiAuthServer.start(
      users: const {
        'cy@example.com': (id: 'user-cy', name: 'Cy', password: 'pw-cy'),
      },
    );
    addTearDown(other.close);
    other.models = const <String>['kiln-model'];
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Annex', url: other.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'cy@example.com', password: 'pw-cy'),
    );

    expect(await chats.get(opened.chatId!), isNull);
    final reads = owui.chats.shareReads.length;
    final again = await chats.openShared(
      SharedLinkRef(url: '${owui.url}/s/pond-7'),
    );
    expect(again.outcome, SharedLinkOutcome.otherAccount);
    expect(again.accountId, first);
    expect(owui.chats.shareReads.length, reads);
    expect(other.chats.shareReads, isEmpty);
  });
}
