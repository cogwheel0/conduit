@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' 
    show BatchedStatements, QueryExecutor, QueryInterceptor;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Holds what is written to [table] while [until] is set, which then [fails].
final class _Writes extends QueryInterceptor {
  String table = 'composer_drafts';
  Completer<void>? until;
  bool fails = false;
  final reached = Completer<void>();

  Future<void> _held(Iterable<String> statements) async {
    if (until case final held?
        when statements.any((it) => it.contains('INTO "$table"'))) {
      if (!reached.isCompleted) reached.complete();
      await held.future;
      if (fails) throw StateError('The disk is full.');
    }
  }

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) async {
    await _held(statements.statements);
    return super.runBatched(executor, statements);
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    await _held([statement]);
    return super.runInsert(executor, statement, args);
  }
}

/// What the user said in a realtime call as its account goes: the chat's scope
/// closes under the call, and the windows and the draft are the services' own.
void main() {
  late CoreRuntime runtime;
  late AccountsService accounts;
  late AuthService auth;
  late DraftsService drafts;
  late TurnsService turns;
  late _Writes writes;
  late FakeOwuiAuthServer owui;
  late List<String> told;
  late Completer<void> isTold;

  const kept =
      'Your last words did not get into the chat. They are in its message box.';
  const words = 'How deep is the pond?';

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('call-words');
    addTearDown(() => temporary.deleteSync(recursive: true));
    writes = _Writes();
    runtime = await startTestCore(
      temporary,
      interceptDatabase: (_) => writes,
    );
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    owui.models = const ['harbor-model'];
    addTearDown(owui.close);
    final events = EventBus();
    told = [];
    isTold = Completer<void>();
    events.attach('window', (event) {
      if (event.event == ConduitEventSpecs.notifyShow.name) {
        told.add(Notice.fromJson(event.payload).message);
        if (!isTold.isCompleted) isTold.complete();
      }
    });
    final windows = UiRequestsService(events);
    runtime.uiRequests.attach(windows);
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    drafts = DraftsService(runtime.container, temporary: TemporaryChats());
  });

  Future<String> signIn(String who) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: '$who@example.com', password: 'pw-$who'),
    );
    return (await accounts.list()).activeAccountId!;
  }

  /// Both sign in; Ada's chat has an answer and a draft, and a call in it has
  /// heard her [words].
  Future<({String ada, String bob, String chat, ChatBridgeCallHost call})>
  heard() async {
    final bob = await signIn('bob');
    final ada = await signIn('ada');
    final sent = await turns.send(
      const SendTurn(text: 'Herons?', model: 'harbor-model'),
    );
    await turns.settled(sent.chatId);
    final chat = sent.chatId;
    await drafts.save(DraftSave(chatId: chat, text: 'And egrets?'));
    final hold = await turns.holdForCall(chatId: chat, model: 'harbor-model');
    late VoiceCallAccount account;
    ChatBridgeCallHost make(Ref ref) {
      account = VoiceCallAccount(
        ref,
        chat: ref.read(activeConversationProvider),
        onGone: () {},
      );
      ref.onDispose(account.close);
      return ChatBridgeCallHost(ref, onNotice: (_) {}, account: account);
    }

    final host = Provider(make);
    final call = ProviderContainer(
      parent: hold.scope.container,
      overrides: [host.overrideWith(make)],
    );
    addTearDown(call.dispose);
    final asked = call.read(host)..heard('one', words);
    // As the call does when its chat closes under it.
    hold.onClosed = account.leave;
    return (ada: ada, bob: bob, chat: chat, call: asked);
  }

  test('a switch puts the words below the draft, and a window that still has '
      'its text from before does not write over them', () async {
    final (:ada, :bob, :chat, call: _) = await heard();
    await accounts.switchTo(AccountRef(accountId: bob));
    await isTold.future;
    check(told).deepEquals([kept]);

    await accounts.switchTo(AccountRef(accountId: ada));
    for (final typed in ['And egrets', 'And egrets, too?']) {
      await drafts.save(DraftSave(chatId: chat, text: typed));
    }
    check((await drafts.get(DraftRef(chatId: chat))).text)
        .equals('And egrets, too?\n$words');
    // Read now, they are the window's own to change.
    await drafts.save(DraftSave(chatId: chat, text: 'And egrets?'));
    check((await drafts.get(DraftRef(chatId: chat))).text)
        .equals('And egrets?');
  });

  test('the windows are told once the words are kept, though the chat has '
      'closed by then', () async {
    final (:ada, :bob, :chat, call: _) = await heard();
    final held = writes.until = Completer<void>();
    final switching = accounts.switchTo(
      AccountRef(accountId: bob),
    );
    await writes.reached.future;
    await pumpEventQueue();
    check(told).isEmpty();
    held.complete();
    writes.until = null;
    await switching;
    await isTold.future;
    check(told).deepEquals([kept]);
    await accounts.switchTo(AccountRef(accountId: ada));
    check((await drafts.get(DraftRef(chatId: chat))).text)
        .equals('And egrets?\n$words');
  });

  const voice = <String, Object?>{'call_id': 'call', 'input_item_id': 'one'};
  final sends = <String, Future<void> Function(ChatBridgeCallHost call)>{
    'handed to the chat\'s model': (call) =>
        call.delegate(words, userVoice: voice),
    'the voice answered itself': (call) => call.recordExchange(
      const RealtimeVoiceExchange(
        userText: words,
        userVoice: voice,
        voiceModel: 'gpt-realtime',
        replyText: 'Two metres.',
        replyVoice: voice,
      ),
    ),
  };
  for (final MapEntry(key: what, value: send) in sends.entries) {
    for (final stored in [true, false]) {
      test('words $what, and being stored as the account goes, are '
          '${stored ? 'the chat\'s alone' : 'kept once that fails'}', () async {
        final (:ada, :bob, :chat, :call) = await heard();
        writes
          ..table = 'messages'
          ..fails = !stored;
        final held = writes.until = Completer<void>();
        send(call).ignore();
        await writes.reached.future;
        // Agreed to: an answer is running.
        final switching = accounts.switchTo(
          AccountRef(accountId: bob, force: true, askedOver: ada),
        );
        await pumpEventQueue();
        check(told).isEmpty();
        writes.until = null;
        held.complete();
        check((await switching).accounts.activeAccountId).equals(bob);
        if (!stored) await isTold.future;
        await pumpEventQueue();
        check(told).deepEquals([if (!stored) kept]);
        await accounts.switchTo(AccountRef(accountId: ada));
        check((await drafts.get(DraftRef(chatId: chat))).text)
            .equals(stored ? 'And egrets?' : 'And egrets?\n$words');
      });
    }
  }

  final ends = <String, Future<void> Function(String ada)>{
    'the user ends to sign in again': (ada) => auth.endSessionToSignInAgain(ada),
    'the server ends': (_) async {
      final ended = Completer<void>();
      final watch = runtime.container.listen(authStateManagerProvider, (
        _,
        next,
      ) {
        if (next.value?.status == AuthStatus.credentialError &&
            !ended.isCompleted) {
          ended.complete();
        }
      });
      owui.revokeSessions();
      owui.changePassword('ada@example.com', 'pw-ada-new');
      runtime.container
          .read(authStateManagerProvider.notifier)
          .onAuthIssue(AuthFailureKind.sessionRejected);
      await ended.future;
      watch.close();
      owui.changePassword('ada@example.com', 'pw-ada');
    },
  };
  for (final MapEntry(key: how, value: end) in ends.entries) {
    test('a session $how keeps the words for the next sign-in', () async {
      final (:ada, bob: _, :chat, call: _) = await heard();
      await end(ada);
      await isTold.future;
      check(told).deepEquals([kept]);
      await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      check((await drafts.get(DraftRef(chatId: chat))).text)
          .equals('And egrets?\n$words');
    });
  }

  test('signing out keeps nothing and says nothing', () async {
    await heard();
    await accounts.signOut(const AccountSignOut());
    await pumpEventQueue();
    check(told).isEmpty();
  });
}
