@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show activeChatIdsProvider, apiServiceProvider;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';

const _asked = ['When is high water?', 'Who lights the lamp?'];

/// Ada's chat with an answer that has ended and no suggestions yet, its window
/// open, on a server where Bob has an account too.
class _OpenChat {
  _OpenChat._(this.runtime, this.owui, this.accounts, this.auth);

  static Future<_OpenChat> start({required Duration linger}) async {
    final before = TurnsService.lingerAfterTurn;
    TurnsService.lingerAfterTurn = linger;
    addTearDown(() => TurnsService.lingerAfterTurn = before);
    final folder = Directory.systemTemp.createTempSync('late-follow-ups');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder, overrides: [onlineIsTheTests]);
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui.models = const ['ebb-model'];
    final events = EventBus();
    final turns = TurnsService(container, events);
    addTearDown(turns.dispose);
    final accounts = AccountsService(container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    final chats = ChatsService(container, events: events)..turns = turns;
    addTearDown(chats.dispose);
    final open = _OpenChat._(runtime, owui, accounts, auth)
      ..events = events
      ..turns = turns
      ..chats = chats;
    final opened = Completer<void>();
    container.listen(appDatabaseProvider, (_, database) {
      if (database != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    await open.signIn('bob');
    open.bob = (await accounts.list()).activeAccountId!;
    await open.signIn('ada');
    await opened.future;

    final ended = Completer<void>();
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) ended.complete();
    });
    open.sent = await turns.send(
      const SendTurn(text: 'Is the boat in?', model: 'ebb-model'),
    );
    events.subscribe('window', EventSubscription(scopes: [open.chatId]));
    await ended.future;
    await turns.settled(open.chatId);
    // The window has read the chat as it is without them.
    check(await open.suggested()).isEmpty();
    final marked = Completer<void>();
    final marks = container.listen(activeChatIdsProvider, (_, active) {
      if (active.contains(open.chatId) && !marked.isCompleted) marked.complete();
    });
    owui.chats.chatActive(open.chatId, active: true);
    await marked.future;
    marks.close();
    if (linger == Duration.zero) {
      while (turns.openMessages(open.chatId) != null) {
        await pumpEventQueue();
      }
    }
    return open;
  }

  final CoreRuntime runtime;
  final FakeOwuiAuthServer owui;
  final AccountsService accounts;
  final AuthService auth;
  late final EventBus events;
  late final TurnsService turns;
  late final ChatsService chats;
  late final SendTurnAccepted sent;
  late final String bob;

  String get chatId => sent.chatId;

  /// Adds an account for [name] and signs in to it, which puts it in use.
  Future<void> signIn(String name) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Quay', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: '$name@example.com', password: 'pw-$name'),
    );
  }

  /// What the account in use signs its requests with.
  String get token =>
      'Bearer ${runtime.container.read(apiServiceProvider)?.authToken}';

  Future<void> switchToBob() async {
    final switched = await accounts.switchTo(AccountRef(accountId: bob));
    check(switched.outcome).equals(AccountChangeOutcome.done);
  }

  Future<List<String>> suggested() async => [
    for (final block in (await chats.get(chatId))!.messages.last.blocks)
      if (block.kind == MessageBlockKind.followUps) ...?block.followUps,
  ];

  /// Open WebUI tells of the suggestions before it saves them.
  void tellSuggestions() => owui.chats.tell(chatId, sent.assistantMessageId, {
    'type': 'chat:message:follow_ups',
    'data': {'follow_ups': _asked},
  });

  /// The window from now on: how often it is told of a change of this chat.
  List<EventEnvelope> listen() {
    final told = <EventEnvelope>[];
    events
      ..attach('window', (envelope) {
        if (envelope.event == ConduitEvents.chatsChanged &&
            envelope.payload['chatId'] == chatId) {
          told.add(envelope);
        }
      })
      ..subscribe('window', EventSubscription(scopes: [chatId]));
    return told;
  }
}

/// The follow-up questions of an answer that has ended, which a slow model makes
/// long after it: a window that stays in the chat reads it again for them.
void main() {
  for (final (late, linger, marked) in [
    ('soon after the turn', const Duration(minutes: 1), true),
    ('once nothing holds the turn any more', Duration.zero, true),
    ('once the chat no longer counts as answering', Duration.zero, false),
  ]) {
    test('suggestions that come $late are told to the window in the chat', () async {
      final open = await _OpenChat.start(linger: linger);
      final container = open.runtime.container;
      if (!marked) {
        // As the server's chat list, asked a few seconds after the answer, has
        // it: it names a chat only while an answer is unfinished.
        final active = container.read(activeChatIdsProvider.notifier);
        active.setInactiveIfUnchanged(
          open.chatId,
          active.activationToken(open.chatId),
        );
        check(container.read(activeChatIdsProvider))
            .not((it) => it.contains(open.chatId));
        await pumpEventQueue();
        await open.turns.settled(open.chatId);
      }

      // The window reads the chat again at each notice. One of the chat list comes
      // by chance: what counts is one that names the chat.
      var shown = Completer<void>();
      var reading = Future<void>.value();
      open.events.attach('window', (envelope) {
        if (envelope.event != ConduitEvents.chatsChanged) return;
        final named = envelope.payload['chatId'] == open.chatId;
        reading = reading.then((_) async {
          final now = await open.suggested();
          if (named && now.length == _asked.length && !shown.isCompleted) {
            shown.complete();
          }
        });
      });
      open.events.subscribe('window', EventSubscription(scopes: [open.chatId]));
      open.tellSuggestions();
      if (linger > Duration.zero) {
        await shown.future;
        shown = Completer<void>();
      }
      // Then it saves them, with no new date for the chat.
      final history =
          (open.owui.chats.stored[open.chatId]!['chat'] as Map)['history']
              as Map;
      ((history['messages'] as Map)[open.sent.assistantMessageId]
              as Map)['followUps'] =
          _asked;
      open.owui.chats.chatActive(open.chatId, active: false);
      await shown.future;
      open.events.detach('window');
      await reading;
      check(await open.suggested()).deepEquals(_asked);
    });
  }

  test('suggestions that came over the socket stay as the chat is read again '
      'before the server has saved them', () async {
    final open = await _OpenChat.start(linger: const Duration(minutes: 1));
    final told = Completer<void>();
    open.events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.chatsChanged &&
          envelope.payload['chatId'] == open.chatId &&
          !told.isCompleted) {
        told.complete();
      }
    });
    open.tellSuggestions();
    await told.future;
    await open.runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(open.chatId);
    check(await open.suggested()).deepEquals(_asked);
  });

  test('a chat still marked as another account comes into use is not read '
      'under that one', () async {
    final open = await _OpenChat.start(linger: Duration.zero);
    final active = activeChatIdsProvider;
    check(open.runtime.container.read(active)).contains(open.chatId);
    final told = open.listen();
    // Ada's own window may still be reading it.
    final ada = open.token;
    await open.switchToBob();
    check(open.token).not((it) => it.equals(ada));
    await pumpEventQueue();
    check(open.runtime.container.read(active)).isEmpty();
    check([
      for (final (index, request) in open.owui.requests.indexed)
        if (request.contains(open.chatId))
          open.owui.headersSeen[index]['authorization'],
    ]).every((it) => it.equals(ada));
    check(told).isEmpty();
  });

  test('suggestions still being stored as another account comes into use are '
      'not told under that one', () async {
    final open = await _OpenChat.start(linger: const Duration(minutes: 1));
    final stored = Completer<void>();
    final storing = open.runtime.container
        .read(chatLocksProvider)
        .runExclusive(open.chatId, () => stored.future);
    final told = open.listen();
    open.tellSuggestions();
    while (open.turns.openMessages(open.chatId)?.last.followUps.isEmpty ??
        true) {
      await pumpEventQueue();
    }
    await open.switchToBob();
    told.clear();
    stored.complete();
    await storing;
    await pumpEventQueue();
    check(told).isEmpty();
  });
}
