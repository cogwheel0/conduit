@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

const _signedOut = {'reason': 'signedOut'};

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
      check(opened.outcome).equals(SharedLinkOutcome.opened);
      final shown = (await chats.get(opened.chatId!))!;
      check(shown.readOnly).isTrue();
      check(shown.messages.first.questionActions!).deepEquals(['copy']);
      final footer = shown.messages.last.answer!;
      check(footer.canRegenerate).isFalse();
      check([
        for (final action in footer.footerActions)
          if (action.enabled) action.id,
      ]).deepEquals(['copy', 'share']);
      check(shown.summary.title).equals('Pond liner sizes');
      check(shown.summary.menu).equals(const ChatMenuAbilities());
      check([
        for (final m in shown.messages) m.content,
      ]).deepEquals(['How big a liner for a 2 m pond?', 'About 3.5 m square.']);
      check(shown.sharedLink?.canClone).equals(true);
      check((await chats.list()).chats.map((c) => c.id))
          .not((it) => it.contains(opened.chatId!));

      // Read Aloud and Save as Note read the shared copy's words.
      check((await chats.answerFor(opened.chatId!, 'pond-a')).content)
          .equals('About 3.5 m square.');
      check(
        (await chats.answerText(
          AnswerRef(chatId: opened.chatId!, messageId: 'pond-a'),
        )).text,
      ).equals('About 3.5 m square.');

      final copy = await chats.cloneShared(opened.chatId!);
      final stored = owui.chats.stored[copy.chatId]!;
      check(stored['user_id']).equals('user-ada');
      check(stored['title']).equals('Clone of Pond liner sizes');
      final mine = (await chats.get(copy.chatId))!;
      check(mine.readOnly).isFalse();
      check(mine.messages.last.content).equals('About 3.5 m square.');
      // The account's own Open WebUI chat: its settings apply to it
      // (Detect Artifacts Automatically reads the account's switch).
      check(mine.abilities.openWebUi).isTrue();
    },
  );

  test("a shared answer's words are read as stored, not as drawn", () async {
    await signIn();
    shareOf('pond-8');
    final messages =
        (((owui.chats.shares['pond-8']!['chat'] as Map)['history']
                as Map)['messages']
            as Map);
    (messages['pond-a'] as Map)['output'] = <Map<String, dynamic>>[
      <String, dynamic>{
        'type': 'reasoning',
        'id': 'rs-1',
        'status': 'completed',
        'summary': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'summary_text', 'text': 'Add the depth.'},
        ],
      },
      <String, dynamic>{
        'type': 'message',
        'id': 'msg-1',
        'role': 'assistant',
        'status': 'completed',
        'content': <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'output_text',
            'text': 'About *3.5 m* square.',
          },
        ],
      },
    ];
    final opened = await chats.openShared(
      SharedLinkRef(url: '${owui.url}/s/pond-8'),
    );
    final id = opened.chatId!;

    // Save as Note, Copy as Markdown and Share read these words.
    check(
      (await chats.answerText(AnswerRef(chatId: id, messageId: 'pond-a'))).text,
    ).equals('About *3.5 m* square.');
    check(
      (await chats.answerText(AnswerRef(chatId: id, messageId: 'pond-q'))).text,
    ).equals('How big a liner for a 2 m pond?');
  });

  test("an answer's citation of an earlier answer's source links that "
      'source, listed after its own', () async {
    await signIn();
    shareOf('pond-10');
    final history =
        ((owui.chats.shares['pond-10']!['chat'] as Map)['history'] as Map);
    Map<String, dynamic> cited(String id, String name, int number) =>
        <String, dynamic>{
          'source': <String, dynamic>{'id': id, 'name': name},
          'document': <String>['Notes on $name.'],
          'metadata': <Map<String, dynamic>>[
            <String, dynamic>{'source': id, 'name': name},
          ],
          'citation_ids': <int>[number],
        };
    final messages = history['messages'] as Map;
    (messages['pond-a'] as Map)
      ..['childrenIds'] = <String>['pond-q2']
      ..['sources'] = [
        cited('liners', 'Liner sizes', 1),
        cited('depths', 'Pond depths', 2),
      ];
    messages['pond-q2'] = <String, dynamic>{
      'id': 'pond-q2',
      'parentId': 'pond-a',
      'childrenIds': <String>['pond-a2'],
      'role': 'user',
      'content': 'And the underlay?',
      'timestamp': 1764000002,
    };
    messages['pond-a2'] = <String, dynamic>{
      'id': 'pond-a2',
      'parentId': 'pond-q2',
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': 'The same size as the liner [1], in fleece [3].',
      'model': 'kiln-model',
      'done': true,
      'timestamp': 1764000003,
      'sources': [cited('fleece', 'Underlay fleece', 3)],
    };
    history['currentId'] = 'pond-a2';

    final opened = await chats.openShared(
      SharedLinkRef(url: '${owui.url}/s/pond-10'),
    );
    final answer = (await chats.get(opened.chatId!))!.messages.last;
    check([for (final source in answer.sources) source.label])
        .deepEquals(['Underlay fleece', 'Liner sizes']);
    check(
      answer.blocks
          .firstWhere((block) => block.kind == MessageBlockKind.text)
          .markdown,
    ).equals(
      'The same size as the liner [1](conduit-cite:2), in fleece '
      '[3](conduit-cite:1).',
    );
    check(
      answer.blocks
          .firstWhere((block) => block.kind == MessageBlockKind.sources)
          .sources!
          .map((source) => source.label),
    ).deepEquals(['Underlay fleece', 'Liner sizes']);
  });

  test('a share stored as a messages list alone, its entries without ids, '
      'reads and clones as the parser names them', () async {
    await signIn();
    shareOf('pond-9');
    final chat = owui.chats.shares['pond-9']!['chat'] as Map<String, dynamic>;
    chat
      ..remove('history')
      ..['messages'] = <Object>[
        <String, dynamic>{
          'role': 'user',
          'content': 'How deep for fish to winter?',
          'timestamp': 1764000000,
        },
        <String, dynamic>{
          'role': 'assistant',
          'content': 'At least 80 cm.',
          'model': 'kiln-model',
          'timestamp': 1764000001,
        },
      ];

    final opened = await chats.openShared(
      SharedLinkRef(url: '${owui.url}/s/pond-9'),
    );
    final shown = (await chats.get(opened.chatId!))!;
    check([
      for (final m in shown.messages) m.content,
    ]).deepEquals(['How deep for fish to winter?', 'At least 80 cm.']);
    // Save as Note reads the stored words under the id the parser gave.
    check(
      (await chats.answerText(
        AnswerRef(chatId: opened.chatId!, messageId: shown.messages.last.id),
      )).text,
    ).equals('At least 80 cm.');

    final copy = await chats.cloneShared(opened.chatId!);
    check([
      for (final m in (await chats.get(copy.chatId))!.messages) m.content,
    ]).deepEquals(['How deep for fish to winter?', 'At least 80 cm.']);
  });

  test('only the most recently used shared chats are kept', () async {
    await signIn();
    final ids = <String>[];
    for (var i = 0; i <= SharedLinkChats.limit; i++) {
      shareOf('pond-$i');
      final opened = await chats.openShared(
        SharedLinkRef(url: '${owui.url}/s/pond-$i'),
      );
      ids.add(opened.chatId!);
      // The first stays in use, so it is kept.
      if (i > 0) check(await chats.get(ids.first)).isNotNull();
    }

    check(await chats.get(ids.first)).isNotNull();
    check(await chats.get(ids[1])).isNull();
    check(await chats.get(ids.last)).isNotNull();
  });

  test('a link to a server no account is on fetches nothing', () async {
    await signIn();
    shareOf('pond-7');

    final opened = await chats.openShared(
      const SharedLinkRef(url: 'https://glaze.example.invalid/s/pond-7'),
    );

    check(opened.outcome).equals(SharedLinkOutcome.noAccount);
    check(opened.server).equals('glaze.example.invalid');
    check(opened.chatId).isNull();
    check(owui.chats.shareReads).isEmpty();
  });

  for (final (what, id, ended, args) in [
    ('that is gone', 'gone-1', false, <String, String>{}),
    // The server says no more of this one than of the one above.
    ('that is gone, once the session has ended,', 'gone-1', true, _signedOut),
    ('there is, once the session has ended,', 'pond-7', true, _signedOut),
  ]) {
    test('a share $what is not found, and says which it is', () async {
      await signIn();
      shareOf('pond-7');
      if (ended) owui.revokeSessions();

      await check(chats.openShared(SharedLinkRef(url: '${owui.url}/s/$id')))
          .throws<RpcError>(
            (it) => it
              ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
              ..has((e) => e.args, 'args').deepEquals(args),
          );
    });
  }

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

      check(opened.outcome).equals(SharedLinkOutcome.ownChat);
      check(opened.chatId).equals('chat-glaze');
    },
  );

  test("a link to a chat of the account's own opens as itself, once it was "
      'read here', () async {
    await signIn();
    Future<SharedLinkOpened> open(String id) =>
        chats.openShared(SharedLinkRef(url: '${owui.url}/c/$id?message=m1'));

    await check(open('chat-404')).throws<RpcError>(
      (it) => it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
    );

    shareOf('pond-9');
    owui.chats.stored['pond-9'] = {
      ...owui.chats.shares['pond-9']!,
      'user_id': 'user-ada',
      'share_id': null,
      'write_access': true,
    };
    final opened = await open('pond-9');
    check(opened.outcome).equals(SharedLinkOutcome.ownChat);
    check(opened.chatId).equals('pond-9');
    check((await chats.get('pond-9'))!.summary.title)
        .equals('Pond liner sizes');
    check(owui.chats.shareReads).isEmpty();
  });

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

    check(await chats.get(opened.chatId!)).isNull();
    final reads = owui.chats.shareReads.length;
    final again = await chats.openShared(
      SharedLinkRef(url: '${owui.url}/s/pond-7'),
    );
    check(again.outcome).equals(SharedLinkOutcome.otherAccount);
    check(again.accountId).equals(first);
    check(owui.chats.shareReads.length).equals(reads);
    check(other.chats.shareReads).isEmpty();
  });
}
