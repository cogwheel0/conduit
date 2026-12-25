@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// A session that ends while the app is open, with nothing saved to sign in
/// again with, asks for the sign-in, and keeps the draft in the box and the
/// message that was refused: both are the account's that wrote them.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AuthService auth;
  late DraftsService drafts;
  late TurnsService turns;
  late StepClock clock;
  late EventBus events;
  late String account;

  const chatId = 'chat-heron';
  const draft = 'And what do egrets eat?';

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('message-session');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    )..models = const ['harbor-model'];
    addTearDown(owui.close);
    owui.chats.seed(chatId, userId: 'user-ada');
    events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    drafts = DraftsService(runtime.container, temporary: TemporaryChats());
    clock = StepClock();
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
    );
    addTearDown(turns.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    account = added.accounts.activeAccountId!;
  });

  /// Once the account's user is bound, its database is open for them.
  Future<AppDatabase> openedFor(String userId) async {
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final opened = Completer<AppDatabase>();
    Future<void> look() async {
      final registry = await storage.getOpenWebUiRegistryStrict();
      final database = runtime.container.read(appDatabaseProvider);
      if (registry.account(account)?.userId == userId &&
          database != null &&
          !opened.isCompleted) {
        opened.complete(database);
      }
    }

    final watches = [
      runtime.container.listen<Object?>(
        openWebUiCertifiedDatabaseServerProvider,
        (_, _) => Future<void>.microtask(look),
        fireImmediately: true,
      ),
      runtime.container.listen<Object?>(
        appDatabaseProvider,
        (_, _) => Future<void>.microtask(look),
      ),
    ];
    final database = await opened.future;
    for (final watch in watches) {
      watch.close();
    }
    return database;
  }

  Future<void> send(String text, {String? to = chatId}) => clock.during(
    turns.send(SendTurn(chatId: to, model: 'harbor-model', text: text)),
  );

  /// Ada, signed in with a token, whose session ends before the second
  /// message.
  Future<void> messageMeetsTheEnd({String? to = chatId}) async {
    await auth.loginWithApiKey(
      ApiKeyLogin(apiKey: owui.sessionFor('ada@example.com')),
    );
    await openedFor('user-ada');
    final answered = Completer<void>();
    events.attach('window', (event) {
      if (event.event == ConduitEvents.turnCompleted && !answered.isCompleted) {
        answered.complete();
      }
    });
    await send('Herons?');
    subscribeWindow(events, turns, 'window', const [chatId]);
    await clock.during(answered.future);
    expect(owui.chats.completions, hasLength(1));
    await drafts.save(const DraftSave(chatId: chatId, text: draft));
    final ended = Completer<void>();
    final watch = runtime.container.listen(authStateManagerProvider, (_, next) {
      if (next.value?.status == AuthStatus.credentialError &&
          !ended.isCompleted) {
        ended.complete();
      }
    });
    addTearDown(watch.close);
    owui.revokeSessions();
    await send('Do herons fly?', to: to);
    await clock.during(ended.future);
    final told = await auth.status();
    expect(told.phase, AuthPhase.credentialError);
    expect(told.errorCode, ConduitErrorCodes.sessionExpired);
    expect(owui.chats.completions, hasLength(1));
  }

  Future<void> signIn(String who) async {
    final signedIn = await auth.loginWithPassword(
      PasswordLogin(username: '$who@example.com', password: 'pw-$who'),
    );
    expect(signedIn.isAuthenticated, isTrue);
  }

  Future<void> outboxEmpties(AppDatabase database) => clock.during(
    database
        .select(database.outboxOps)
        .watch()
        .firstWhere((ops) => ops.isEmpty),
  );

  Future<String> draftInTheBox() async =>
      (await drafts.get(const DraftRef(chatId: chatId))).text;

  test('the draft and the refused message are there after signing in again, '
      'and the message goes once', () async {
    await messageMeetsTheEnd();
    await signIn('ada');
    final database = await openedFor('user-ada');
    await outboxEmpties(database);

    expect(owui.chats.completions, hasLength(2));
    expect('${owui.chats.stored[chatId]}', contains('Do herons fly?'));
    expect(await draftInTheBox(), draft);
  });

  test('so is the first message of a new chat, which goes once', () async {
    await messageMeetsTheEnd(to: null);
    await signIn('ada');
    await outboxEmpties(await openedFor('user-ada'));

    expect(owui.chats.completions, hasLength(2));
    expect(
      owui.chats.stored.values.where((chat) => '$chat'.contains('fly?')),
      hasLength(1),
    );
  });

  test('neither goes to somebody else who signs in there', () async {
    await messageMeetsTheEnd();
    await signIn('bob');
    final database = await openedFor('user-bob');
    await outboxEmpties(database);

    expect(await draftInTheBox(), isEmpty);
    expect(owui.chats.completions, hasLength(1));
    expect('${owui.chats.stored[chatId]}', isNot(contains('fly')));
  });
}
