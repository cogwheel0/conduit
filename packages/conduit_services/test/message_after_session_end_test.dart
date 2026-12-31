@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show browserAuthPortProvider;
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/sign_in_failure.dart'
    show openWebUiSessionEndedMessage;
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, durableSend;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatDraftQueueSendProvider;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart'
    show chatVoiceSendProvider;
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart'
    show InMemorySecureKeyValueStore;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart' show ApiService;
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/chat_locks.dart'
    show ConversationLocks, chatLocksProvider;
import 'package:conduit_core/utils/debug_logger.dart' show DebugLogger;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:riverpod/riverpod.dart'
    show ProviderContainer, ProviderSubscription;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// Says when a message waits for its chat's rows.
final class _Locks extends ConversationLocks {
  static final _waits = Object();

  /// Runs [send], and completes [waits] once it asks for a chat's rows. What
  /// else asks meanwhile, as a sync does, says nothing of the message.
  static T watch<T>(Completer<void> waits, T Function() send) =>
      runZoned(send, zoneValues: {_waits: waits});

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) {
    final done = super.runExclusive(chatId, action);
    if (Zone.current[_waits] case final Completer<void> waits
        when !waits.isCompleted) {
      waits.complete();
    }
    return done;
  }
}

/// A browser the user closes, without a sign-in, once [closes] completes.
final class _Browser extends BrowserSignInService {
  _Browser({required super.port});

  Future<void>? closes;

  @override
  Future<BrowserSignInGrant?> authorize({
    required ApiService api,
    required BrowserSignInConfig config,
    required String serverId,
    String? prompt,
    String? loginHint,
    bool Function()? stopped,
  }) async {
    await closes;
    return null;
  }
}

/// Hands on each line that is logged.
final class _Log implements LogSink {
  _Log(this.onLine);

  final void Function(String line) onLine;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => onLine(message);
}

/// A keychain that can hold a sign-in being stored where the app shows it
/// already: at the write after its token's.
final class _Keychain extends InMemorySecureKeyValueStore {
  Completer<void> _reached = Completer<void>();
  Completer<void>? _goesOn;
  bool _tokenWritten = false;

  /// Holds the next sign-in until [letGo]. [held] completes there.
  void holdNext() {
    _tokenWritten = false;
    _goesOn = Completer<void>();
    _reached = Completer<void>();
  }

  Future<void> get held => _reached.future;

  void letGo() {
    _goesOn?.complete();
    _goesOn = null;
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    if (_goesOn case final goesOn? when _tokenWritten) {
      if (!_reached.isCompleted) _reached.complete();
      await goesOn.future;
    }
    if (key == 'auth_token_v2') _tokenWritten = true;
    await super.write(key: key, value: value);
  }
}

/// Counts the pulls asked for, and can fail to make due what waits.
final class _Engine extends SyncEngine {
  final pulls = <String>[];
  bool dueFails = false;

  @override
  Future<void> makeWaitingDue() =>
      dueFails ? Future.error(StateError('disk full')) : super.makeWaitingDue();

  @override
  Future<PullResult?> requestPull({required String reason}) {
    pulls.add(reason);
    return super.requestPull(reason: reason);
  }
}

/// A session that ends while the app is open, with nothing saved to sign in
/// again with, asks for the sign-in, and keeps the draft in the box and the
/// message that was refused: both are the account's that wrote them.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AuthService auth;
  late DraftsService drafts;
  late TurnsService turns;
  late ChatsService chats;
  late StepClock clock;
  late _Locks locks;
  late _Engine engine;
  late _Keychain keychain;
  late EventBus events;
  late String account;

  /// While set, the outbox sends nothing until it completes.
  Completer<void>? holdOutbox;

  /// Completes once a session's end waits for a message on its way.
  Completer<void>? endWaits;

  const chatId = 'chat-heron';
  const draft = 'And what do egrets eat?';

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('message-session');
    addTearDown(() => temporary.deleteSync(recursive: true));
    locks = _Locks();
    clock = StepClock();
    endWaits = holdOutbox = null;
    runtime = await startTestCore(
      temporary,
      secureStore: keychain = _Keychain(),
      outboxDrainGate: () => holdOutbox?.future ?? Future.value(),
      overrides: [
        chatLocksProvider.overrideWithValue(locks),
        browserSignInServiceProvider.overrideWith(
          (ref) => _Browser(port: ref.watch(browserAuthPortProvider)),
        ),
        syncEngineProvider.overrideWith(() => engine = _Engine()),
        messagesOnTheirWayProvider.overrideWithValue(
          MessagesOnTheirWay(
            pause: (limit) {
              if (endWaits case final waits? when !waits.isCompleted) {
                waits.complete();
              }
              return clock.pause(limit);
            },
          ),
        ),
      ],
    );
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
              'bob@example.com': (
                id: 'user-bob',
                name: 'Bob',
                password: 'pw-bob',
              ),
            },
          )
          ..models = const ['harbor-model'];
    addTearDown(owui.close);
    owui.chats.seed(chatId, userId: 'user-ada');
    events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    drafts = DraftsService(runtime.container, temporary: TemporaryChats());
    final queued = QueuedCompletionsService(runtime.container, events);
    addTearDown(queued.dispose);
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      queued: queued,
    );
    addTearDown(turns.dispose);
    chats = ChatsService(
      runtime.container,
      events: events,
      pause: clock.pause,
      queued: queued,
    )..turns = turns;
    addTearDown(chats.dispose);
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

  /// Ada, signed in with a token unless [signedIn] otherwise, with one answer
  /// in the chat and a draft.
  Future<void> chatWithAnAnswer({Future<void> Function()? signedIn}) async {
    signedIn == null
        ? await auth.loginWithApiKey(
            ApiKeyLogin(apiKey: owui.sessionFor('ada@example.com')),
          )
        : await signedIn();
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
    check(owui.chats.completions).length.equals(1);
    await drafts.save(const DraftSave(chatId: chatId, text: draft));
  }

  /// Completes as the sign-in state next becomes [status].
  Future<void> nextStatus(AuthStatus status) {
    final ended = Completer<void>();
    final watch = runtime.container.listen(authStateManagerProvider, (_, next) {
      if (next.value?.status == status && !ended.isCompleted) {
        ended.complete();
      }
    });
    addTearDown(watch.close);
    return ended.future;
  }

  /// Completes once the app is told that the session ended.
  Future<void> theEnd() => nextStatus(AuthStatus.credentialError);

  /// Ada's session ends before the second message.
  Future<void> messageMeetsTheEnd({String? to = chatId}) async {
    await chatWithAnAnswer();
    final ended = theEnd();
    owui.revokeSessions();
    await send('Do herons fly?', to: to);
    await clock.during(ended);
    final told = await auth.status();
    check(told.phase).equals(AuthPhase.credentialError);
    check(told.errorCode).equals(ConduitErrorCodes.sessionExpired);
    check(owui.chats.completions).length.equals(1);
  }

  /// The session ends as anything else is refused, not the message. One on
  /// its way is waited for no longer than the limit.
  Future<void> endSession() async {
    final ended = theEnd();
    final waits = endWaits = Completer<void>();
    owui.revokeSessions();
    runtime.container
        .read(authStateManagerProvider.notifier)
        .onAuthIssue(AuthFailureKind.sessionRejected);
    await Future.any([ended, waits.future]);
    if (waits.isCompleted) clock.advance(MessagesOnTheirWay.limit);
    await ended;
  }

  /// Asks for a turn in the chat while something else holds its rows, and ends
  /// the session once the message waits for them. Returns the turn's answer,
  /// and what lets go of the rows.
  Future<(Future<SendTurnAccepted>, Future<void> Function())> held(
    Future<SendTurnAccepted> Function() ask,
  ) async {
    // No sync takes the rows in between.
    final lists = owui.chats.holdChatLists = Completer<void>();
    addTearDown(() {
      if (!lists.isCompleted) lists.complete();
    });
    await clock.during(turns.settled(chatId));
    await pumpEventQueue();
    final rows = Completer<void>();
    addTearDown(() {
      if (!rows.isCompleted) rows.complete();
    });
    final holding = runtime.container
        .read(chatLocksProvider)
        .runExclusive(chatId, () => rows.future);
    final waits = Completer<void>();
    final sending = _Locks.watch(waits, ask)..ignore();
    await clock.during(waits.future);
    await endSession();
    return (
      sending,
      () async {
        rows.complete();
        await holding;
        lists.complete();
        owui.chats.holdChatLists = null;
      },
    );
  }

  Future<void> signIn(String who) async {
    final signedIn = await auth.loginWithPassword(
      PasswordLogin(username: '$who@example.com', password: 'pw-$who'),
    );
    check(signedIn.isAuthenticated).isTrue();
  }

  Future<void> outboxEmpties(AppDatabase database) => clock.during(
    database
        .select(database.outboxOps)
        .watch()
        .firstWhere((ops) => ops.isEmpty),
  );

  Future<String> draftInTheBox() async =>
      (await drafts.get(const DraftRef(chatId: chatId))).text;

  Future<void> isRefused(Future<Object?> turn) => check(turn).throws<RpcError>(
    (it) =>
        it.has((e) => e.code, 'code').equals(ConduitErrorCodes.sessionExpired),
  );

  /// The first question and its answer, by id.
  Future<(String, String)> firstTurn() async {
    final database = runtime.container.read(appDatabaseProvider)!;
    final rows = await database.select(database.messages).get();
    return (
      rows.singleWhere((m) => m.role == 'user').id,
      rows.singleWhere((m) => m.role == 'assistant').id,
    );
  }

  /// Asks for a turn, and has the server refuse the session while the turn
  /// waits for the first answer's stored copy, which comes after that.
  Future<void> refusedMeanwhile(
    Future<void> Function(String question) ask, {
    Future<void> Function()? signedIn,
    void Function()? over,
    Future<void> Function()? meanwhile,
    Future<void> Function()? after,
  }) async {
    final reads = owui.chats.holdChatReads = Completer<void>();
    owui.chats.chatReadsToPass = 1; // As the chat opens.
    addTearDown(() {
      if (!reads.isCompleted) reads.complete();
    });
    await chatWithAnAnswer(signedIn: signedIn);
    final (question, _) = await firstTurn();
    final ended = theEnd();
    final waits = endWaits = Completer<void>();
    owui.revokeSessions();
    over?.call();
    final going = ask(question);
    runtime.container
        .read(authStateManagerProvider.notifier)
        .onAuthIssue(AuthFailureKind.sessionRejected);
    await Future.any([going, waits.future]);
    check(waits.isCompleted).isTrue();
    await meanwhile?.call();
    owui.chats.holdChatReads = null;
    reads.complete();
    await clock.during(going);
    await ended;
    await after?.call();
    check(owui.chats.completions).length.equals(1);

    await signIn('ada');
    await outboxEmpties(await openedFor('user-ada'));
    check(owui.chats.completions).length.equals(2);
    check('${owui.chats.stored[chatId]}').contains('Do herons fly?');
  }

  /// Nothing of the second message is here or went out, after a sign-in too.
  Future<void> neverStored() async {
    await signIn('ada');
    final database = await openedFor('user-ada');
    await outboxEmpties(database);
    check(owui.chats.completions).length.equals(1);
    check(await database.select(database.messages).get()).every(
      (it) =>
          it.has((m) => m.content, 'content').not((it) => it.contains('fly')),
    );
  }

  test('the draft and the refused message are there after signing in again, '
      'and the message goes once', () async {
    await messageMeetsTheEnd();
    await signIn('ada');
    final database = await openedFor('user-ada');
    await outboxEmpties(database);

    check(owui.chats.completions).length.equals(2);
    check('${owui.chats.stored[chatId]}').contains('Do herons fly?');
    check(await draftInTheBox()).equals(draft);
  });

  test('a message asked for before the session is found over goes once after '
      'signing in again', () async {
    await refusedMeanwhile(
      (_) => turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'harbor-model',
          text: 'Do herons fly?',
        ),
      ),
    );
  });

  // What is saved could sign in again, until the server refuses that, too: it
  // is asked once, and what it said then ends the session after the wait.
  // Nothing that comes meanwhile asks it again, or calls the end off.
  for (final (what, comes)
      in <(String, Future<void> Function(AuthStateManager))>[
        (
          'a saved password is refused',
          (auth) async => auth.onAuthIssue(AuthFailureKind.sessionRejected),
        ),
        (
          'a session the app renews is refused',
          (auth) async => auth.onAuthIssue(AuthFailureKind.sessionRejected),
        ),
        (
          'a browser sign-in is begun and called off',
          (auth) => auth.loginWithBrowser(
            config: const BrowserSignInConfig(
              provider: 'oidc',
              clientId: 'app',
            ),
            canCommit: () => false,
          ),
        ),
        ('a request says the token is no good', (a) => a.onTokenInvalidated()),
        ('the saved sign-in is asked for', (auth) => auth.silentLogin()),
        (
          'its proxy signs in again',
          (auth) async {
            final server = await runtime.container.read(
              activeServerProvider.future,
            );
            await auth.renewRefusedSession(
              runtime.container.read(authStateManagerProvider).value!.token!,
              from: server!,
              through: server,
              userId: 'user-ada',
              mayBegin: () => true,
            );
          },
        ),
      ]) {
    test(
      'so does one sent as $what, and the session ends once after it',
      () async {
        final renews = what.contains('renews');
        final route = renews
            ? 'POST /api/v1/auths/sessions/refresh'
            : 'POST /api/v1/auths/signin';
        final tried = <String>[];
        await refusedMeanwhile(
          (_) => turns.send(
            const SendTurn(
              chatId: chatId,
              model: 'harbor-model',
              text: 'Do herons fly?',
            ),
          ),
          signedIn: () {
            owui.sessionRoutes.enabled = renews;
            return signIn('ada');
          },
          over: () {
            owui.sessionRoutes.endAll();
            owui.changePassword('ada@example.com', 'pw-ada-new');
            owui.onRequest = (request) {
              if (request == route) tried.add(request);
            };
          },
          meanwhile: () async {
            await comes(
              runtime.container.read(authStateManagerProvider.notifier),
            );
            await pumpEventQueue();
          },
          after: () async {
            check(tried).length.equals(1);
            // Nor does the refused session come back with the app.
            final storage = runtime.container.read(
              optimizedStorageServiceProvider,
            );
            check(await storage.getAuthToken()).isNull();
            owui.onRequest = null;
            owui.changePassword('ada@example.com', 'pw-ada');
          },
        );
      },
    );
  }

  for (final inBrowser in [false, true]) {
    test(
      'a sign-in under way as the wait is over comes first, and ${inBrowser ? 'called off leaves the session to end' : 'failed says so itself'}',
      () async {
        await signIn('ada');
        await openedFor('user-ada');
        final container = runtime.container;
        final manager = container.read(authStateManagerProvider.notifier);
        const config = BrowserSignInConfig(provider: 'oidc', clientId: 'app');
        await manager.saveBrowserSignInConfig(
          accountId: container.read(apiServiceProvider)!.serverConfig.id,
          config: config,
        );
        final message = Completer<void>();
        final going = container
            .read(messagesOnTheirWayProvider)
            .during(() => message.future);
        final waits = endWaits = Completer<void>();
        owui.revokeSessions();
        owui.changePassword('ada@example.com', 'pw-ada-new');
        manager.onAuthIssue(AuthFailureKind.sessionRejected);
        await waits.future;

        final answers = Completer<void>();
        addTearDown(() {
          if (!answers.isCompleted) answers.complete();
        });
        final Future<void> over;
        if (inBrowser) {
          (container.read(browserSignInServiceProvider) as _Browser).closes =
              answers.future;
          over = manager.loginWithBrowser(config: config);
        } else {
          owui.holdConfig = answers;
          final begun = nextStatus(AuthStatus.loading);
          over = check(
            auth.loginWithPassword(
              const PasswordLogin(username: 'ada@example.com', password: 'no'),
            ),
          ).throws<RpcError>();
          await begun;
        }
        message.complete();
        await going;
        await pumpEventQueue();
        AuthStatus now() =>
            container.read(authStateManagerProvider).value!.status;
        check(now()).not((it) => it.equals(AuthStatus.credentialError));

        final ended = theEnd();
        owui.holdConfig = null;
        answers.complete();
        await over;
        if (inBrowser) await ended;
        await pumpEventQueue();
        check(now())
            .equals(inBrowser ? AuthStatus.credentialError : AuthStatus.error);
        check(container.read(authStateManagerProvider).value?.token).isNull();
      },
    );
  }

  test('a sign-in taken back as it is stored leaves the end that waits: the '
      'saved one is not asked again', () async {
    await signIn('ada');
    await openedFor('user-ada');
    final container = runtime.container;
    final manager = container.read(authStateManagerProvider.notifier);
    String? inUse() => container.read(authStateManagerProvider).value?.token;
    final refused = inUse();
    final message = Completer<void>();
    final going = container
        .read(messagesOnTheirWayProvider)
        .during(() => message.future);
    final waits = endWaits = Completer<void>();
    owui.revokeSessions();
    owui.changePassword('ada@example.com', 'pw-ada-new');
    manager.onAuthIssue(AuthFailureKind.sessionRejected);
    await waits.future;

    // Called off once it shows, before the device has it for good.
    final pasted = owui.sessionFor('ada@example.com');
    var shown = false;
    final watch = container.listen(
      authStateManagerProvider,
      (_, next) => shown |= next.value?.token == pasted,
    );
    addTearDown(watch.close);
    check(await manager.loginWithApiKey(pasted, canCommit: () => !shown))
        .isFalse();
    check(shown).isTrue();
    check(inUse()).equals(refused);

    final tried = <String>[];
    owui.onRequest = (request) {
      if (request == 'POST /api/v1/auths/signin') tried.add(request);
    };
    manager.onAuthIssue(AuthFailureKind.sessionRejected);
    await pumpEventQueue();
    check(await manager.silentLogin()).isFalse();
    check(tried).isEmpty();
    final ended = theEnd();
    message.complete();
    await going;
    await ended;
    check(inUse()).isNull();
  });

  test('a session refused while an earlier end still waits ends by its own '
      'refusal, and says why', () async {
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    // The saved sign-in is refused, too, and the session's end waits.
    Future<void> refused() {
      final waits = Completer<void>();
      DebugLogger.sink = _Log((line) {
        if (line.contains('Session end waits')) waits.complete();
      });
      runtime.container
          .read(authStateManagerProvider.notifier)
          .onAuthIssue(AuthFailureKind.sessionRejected);
      return waits.future;
    }

    owui.sessionRoutes.enabled = true;
    await signIn('ada');
    await openedFor('user-ada');
    final container = runtime.container;
    final message = Completer<void>();
    final going = container
        .read(messagesOnTheirWayProvider)
        .during(() => message.future);
    owui.sessionRoutes.endAll();
    owui.revokeSessions();
    await refused();

    owui.sessionRoutes.enabled = false;
    await signIn('ada');
    owui.revokeSessions();
    owui.changePassword('ada@example.com', 'pw-ada-new');
    await refused();

    final ended = theEnd();
    message.complete();
    await going;
    await ended;
    check(container.read(authStateManagerProvider).value?.error)
        .isNotNull()
        .not((it) => it.equals(openWebUiSessionEndedMessage));
    await pumpEventQueue();
    final storage = container.read(optimizedStorageServiceProvider);
    check(await storage.getSavedCredentialsStrict()).isNull();
    check(await storage.getAuthToken()).isNull();
  });

  // Older servers can give every sign-in the same token.
  for (final sameToken in [false, true]) {
    test('a sign-in made while the end waits is left as it is'
        '${sameToken ? ', its token the refused one' : ''}', () async {
      await signIn('ada');
      await openedFor('user-ada');
      final container = runtime.container;
      final message = Completer<void>();
      final going = container
          .read(messagesOnTheirWayProvider)
          .during(() => message.future);
      final waits = endWaits = Completer<void>();
      owui.revokeSessions();
      owui.changePassword('ada@example.com', 'pw-ada-new');
      container
          .read(authStateManagerProvider.notifier)
          .onAuthIssue(AuthFailureKind.sessionRejected);
      await waits.future;
      owui.changePassword('ada@example.com', 'pw-ada');
      if (sameToken) owui.nextToken = owui.lastIssued;
      await signIn('ada');
      message.complete();
      await going;
      await pumpEventQueue();

      check((await auth.status()).isAuthenticated).isTrue();
      check(container.read(authStateManagerProvider).value?.token)
          .equals(owui.lastIssued);
      check(
        await container.read(optimizedStorageServiceProvider).getAuthToken(),
      ).equals(owui.lastIssued);
      check(
        await container
            .read(optimizedStorageServiceProvider)
            .getSavedCredentialsStrict(),
      ).isNotNull()['password'].equals('pw-ada');
    });
  }

  /// Has the next sign-in, given [token], held as it is stored: shown, and not
  /// kept yet.
  Future<void> holdSignInWith(String token) async {
    owui.changePassword('ada@example.com', 'pw-ada');
    owui.nextToken = token;
    // Taking this back is the last thing a sign-in writes.
    await runtime.container
        .read(optimizedStorageServiceProvider)
        .notePastedTokenSignInCleared(account);
    addTearDown(keychain.letGo);
    keychain.holdNext();
  }

  /// Ada is signed in, as before, with [token].
  Future<void> staysSignedIn(String token) async {
    await pumpEventQueue();
    final container = runtime.container;
    final storage = container.read(optimizedStorageServiceProvider);
    check((await auth.status()).isAuthenticated).isTrue();
    check(container.read(authStateManagerProvider).value?.token).equals(token);
    check(await storage.getAuthToken()).equals(token);
    check(await storage.getSavedCredentialsStrict())
        .isNotNull()['password']
        .equals('pw-ada');
  }

  // The proxy's renewal files its cookies between the two.
  for (final beingStored in [false, true]) {
    test('a session refused through its proxy does not end once it is signed '
        'in to again${beingStored ? ', though that is not stored yet' : ''}', () async {
      await signIn('ada');
      await openedFor('user-ada');
      final container = runtime.container;
      final manager = container.read(authStateManagerProvider.notifier);
      final server = await container.read(activeServerProvider.future);
      final token = owui.lastIssued!;
      owui.revokeSessions();
      owui.changePassword('ada@example.com', 'pw-ada-new');
      final over = await manager.renewRefusedSession(
        token,
        from: server!,
        through: server,
        userId: 'user-ada',
        mayBegin: () => true,
      );
      check(over).isA<RefusedSessionEnded>();

      await holdSignInWith(token);
      manager.onAuthIssue(AuthFailureKind.sessionRejected);
      await keychain.held;
      if (!beingStored) {
        keychain.letGo();
        await pumpEventQueue();
      }
      final ending = manager.endRefusedSession(over as RefusedSessionEnded);
      await pumpEventQueue();
      keychain.letGo();
      check(await ending).isFalse();
      await staysSignedIn(token);
    });
  }

  test('a silent sign-in being stored as the wait is over comes first, its '
      'token the refused one', () async {
    await signIn('ada');
    await openedFor('user-ada');
    final container = runtime.container;
    final manager = container.read(authStateManagerProvider.notifier);
    final token = owui.lastIssued!;
    final message = Completer<void>();
    final going = container
        .read(messagesOnTheirWayProvider)
        .during(() => message.future);
    final waits = endWaits = Completer<void>();
    owui.revokeSessions();
    owui.changePassword('ada@example.com', 'pw-ada-new');
    manager.onAuthIssue(AuthFailureKind.sessionRejected);
    await waits.future;

    // Read again, the keychain has no token: what is saved signs in.
    await container.read(optimizedStorageServiceProvider).deleteAuthToken();
    await holdSignInWith(token);
    await manager.refresh();
    await keychain.held;
    check(container.read(authStateManagerProvider).value?.token).equals(token);
    message.complete();
    await going;
    await pumpEventQueue();
    keychain.letGo();
    await staysSignedIn(token);
  });

  test('so does an edit', () async {
    await refusedMeanwhile(
      (question) => turns.edit(
        EditTurn(
          chatId: chatId,
          messageId: question,
          model: 'harbor-model',
          text: 'Do herons fly?',
        ),
      ),
    );
  });

  // The core's own sends, which no window asked for.
  for (final (what, say)
      in <(String, Future<void> Function(ProviderContainer))>[
        (
          'words said in a call',
          (scope) => scope.read(chatVoiceSendProvider)(null, 'Do herons fly?'),
        ),
        (
          'a queued batch',
          (scope) => scope.read(chatDraftQueueSendProvider)(
            null,
            'Do herons fly?',
            const [],
            attachmentStates: const [],
          ),
        ),
      ]) {
    test('so does $what', () async {
      await refusedMeanwhile((_) async {
        final hold = await turns.holdForCall(
          chatId: chatId,
          model: 'harbor-model',
        );
        addTearDown(hold.release);
        await say(hold.scope.container);
      });
    });
  }

  test('so does one the app itself sends, which goes to no service', () async {
    await chatWithAnAnswer();
    await clock.during(turns.settled(chatId));
    final container = runtime.container;
    container
        .read(activeConversationProvider.notifier)
        .set(await readSettled(container, loadConversationProvider(chatId).future));
    final page = container.listen(chatMessagesProvider, (_, _) {});
    addTearDown(page.close);
    container
        .read(selectedModelProvider.notifier)
        .set(
          (await container.read(modelsProvider.future))
              .singleWhere((model) => model.id == 'harbor-model'),
        );
    final rows = Completer<void>();
    final holding = locks.runExclusive(chatId, () => rows.future);
    final asked = Completer<void>();
    final sending = _Locks.watch(
      asked,
      () => durableSend(container, 'Do herons fly?', null),
    );
    await asked.future;
    final ended = theEnd();
    final waits = endWaits = Completer<void>();
    owui.revokeSessions();
    container
        .read(authStateManagerProvider.notifier)
        .onAuthIssue(AuthFailureKind.sessionRejected);
    await Future.any([ended, waits.future]);
    check(waits.isCompleted).isTrue();
    rows.complete();
    await holding;
    await sending;
    await ended;

    await signIn('ada');
    await outboxEmpties(await openedFor('user-ada'));
    check(owui.chats.completions).length.equals(2);
  });

  test('so is the first message of a new chat, which goes once', () async {
    await messageMeetsTheEnd(to: null);
    await signIn('ada');
    await outboxEmpties(await openedFor('user-ada'));

    check(owui.chats.completions).length.equals(2);
    check(owui.chats.stored.values.where((chat) => '$chat'.contains('fly?')))
        .length
        .equals(1);
  });

  test('a window that learns of the new chat from the reply finds its answer '
      'waiting, not being written, as soon as it can read it', () async {
    await chatWithAnAnswer();
    final ended = theEnd();
    owui.revokeSessions();
    final accepted = await clock.during(
      turns.send(const SendTurn(model: 'harbor-model', text: 'Do herons fly?')),
    );
    await clock.during(ended);
    subscribeWindow(events, turns, 'late', [accepted.chatId]);
    // Signed out, no chat is read: the sign-in page is up.
    check(await chats.get(accepted.chatId)).isNull();

    // Read before the message is on its way: then its answer is being written.
    final outbox = holdOutbox = Completer<void>();
    addTearDown(outbox.complete);
    await signIn('ada');
    await openedFor('user-ada');
    final waiting = (await chats.get(accepted.chatId))!.messages.last;
    check(waiting.id).equals(accepted.assistantMessageId);
    check(waiting.streaming).isFalse();
    check(waiting.queued).isNotNull();
  });

  test('a message told as not sent, as it could not be stored in time, is '
      'never stored', () async {
    await chatWithAnAnswer();
    final (sending, letGo) = await held(
      () => turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'harbor-model',
          text: 'Do herons fly?',
        ),
      ),
    );
    clock.advance(const Duration(seconds: 5));
    await isRefused(sending);

    await letGo();
    await neverStored();
  });

  test('an edit told as not sent is never stored either', () async {
    await chatWithAnAnswer();
    final (question, _) = await firstTurn();
    final (editing, letGo) = await held(
      () => turns.edit(
        EditTurn(
          chatId: chatId,
          messageId: question,
          model: 'harbor-model',
          text: 'Do herons fly?',
        ),
      ),
    );
    clock.advance(const Duration(seconds: 5));
    await isRefused(editing);

    await letGo();
    await neverStored();
  });

  test(
    'an edit stored as the session ends is told as sent, and goes once',
    () async {
      await chatWithAnAnswer();
      final (question, _) = await firstTurn();
      final (editing, letGo) = await held(
        () => turns.edit(
          EditTurn(
            chatId: chatId,
            messageId: question,
            model: 'harbor-model',
            text: 'Do herons fly?',
          ),
        ),
      );
      await letGo();
      check((await clock.during(editing)).chatId).equals(chatId);

      await signIn('ada');
      await outboxEmpties(await openedFor('user-ada'));
      check(owui.chats.completions).length.equals(2);
    },
  );

  for (final (what, again) in [
    (
      'a message in a temporary chat',
      (TurnsService turns, String _) => turns.send(
        const SendTurn(
          model: 'harbor-model',
          text: 'Do herons fly?',
          temporary: true,
        ),
      ),
    ),
    (
      'a regeneration',
      (TurnsService turns, String answer) => turns.regenerate(
        RegenerateTurn(
          chatId: chatId,
          messageId: answer,
          model: 'harbor-model',
        ),
      ),
    ),
    (
      'a continuation',
      (TurnsService turns, String answer) =>
          turns.continueAnswer(ContinueTurn(chatId: chatId, messageId: answer)),
    ),
  ]) {
    test('$what the server takes as the session ends is told as sent, however '
        'long it takes', () async {
      await chatWithAnAnswer();
      final (_, answer) = await firstTurn();
      await clock.during(turns.settled(chatId));
      final admitted = owui.chats.holdAdmission = Completer<void>();
      final asked = owui.chats.admissionAsked = Completer<void>();
      final going = again(turns, answer);
      Object? told;
      unawaited(
        going.then<void>((it) => told = it, onError: (Object e) => told = e),
      );
      await clock.during(asked.future);
      await endSession();
      clock.advance(const Duration(seconds: 5));
      await pumpEventQueue();
      check(told).isNull();

      admitted.complete();
      check((await clock.during(going)).assistantMessageId).isNotEmpty();
      check(owui.chats.completions).length.equals(2);
    });
  }

  test('a message to two models, stored as the session ends, is told as sent '
      'and goes once', () async {
    owui.models = const ['harbor-model', 'kiln-model'];
    await chatWithAnAnswer();
    // As a window's `models.current` does.
    await runtime.container.read(defaultModelProvider.future);
    final (sending, letGo) = await held(
      () => turns.send(
        const SendTurn(
          chatId: chatId,
          text: 'Do herons fly?',
          compareModels: ['harbor-model', 'kiln-model'],
        ),
      ),
    );
    final failed = <Object?>[];
    events.attach('columns', (event) {
      if (event.event == ConduitEvents.turnFailed) {
        failed.add(event.payload['messageId']);
      }
    });
    subscribeWindow(events, turns, 'columns', const [chatId]);
    await letGo();
    final accepted = await clock.during(sending);
    check(accepted.chatId).equals(chatId);
    // Each column's answer ends in the window, not the first one's alone.
    check(failed).length.equals(2);
    check(failed.first).equals(accepted.assistantMessageId);

    await signIn('ada');
    await outboxEmpties(await openedFor('user-ada'));
    check(owui.chats.completions).length.equals(2);
  });

  test('a new Hermes chat in the app is told as sent once its run starts, not '
      'once it is answered', () async {
    await chatWithAnAnswer();
    final hermesServer = await FakeHermesServer.start();
    addTearDown(hermesServer.close);
    final offered = Completer<Model>();
    final watch = runtime.container.listen(modelsProvider, (_, next) {
      final agent = next.value
          ?.where((m) => m.id.startsWith('hermes:agent:'))
          .firstOrNull;
      if (agent != null && !offered.isCompleted) offered.complete(agent);
    });
    addTearDown(watch.close);
    final hermes = HermesService(runtime.container);
    addTearDown(hermes.dispose);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    final agent = await offered.future;
    final app = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      hermes: hermes,
      followsAppChat: true,
    );
    addTearDown(app.dispose);
    final page = runtime.container.listen(chatMessagesProvider, (_, _) {});
    addTearDown(page.close);
    final made = hermesServer.holdNewSessions = Completer<void>();
    addTearDown(() {
      if (!made.isCompleted) made.complete();
      hermesServer.release('tide');
    });

    final sending = app.send(
      SendTurn(model: agent.id, text: 'hold:tide High water?', openChat: true),
    )..ignore();
    await clock.during(hermesServer.newSessionAsked.future);
    await endSession();
    made.complete();
    await clock.during(hermesServer.runHeld('tide'));

    check((await clock.during(sending)).chatId).isNotEmpty();
  });

  test('the chats are read after signing in again, also when what waits can\'t '
      'be made due', () async {
    await chatWithAnAnswer();
    await endSession();
    engine
      ..dueFails = true
      ..pulls.clear();
    await signIn('ada');
    await openedFor('user-ada');
    await pumpEventQueue();
    check(engine.pulls).contains('account-certified');
  });

  test(
    'a turn whose account goes as it begins is refused as soon as it ends',
    () async {
      await chatWithAnAnswer();
      final (_, answer) = await firstTurn();
      await clock.during(turns.settled(chatId));
      final container = runtime.container;
      container
          .read(activeConversationProvider.notifier)
          .set(await readSettled(container, loadConversationProvider(chatId).future));
      final app = TurnsService(
        container,
        events,
        now: clock.now,
        pause: clock.pause,
        followsAppChat: true,
      );
      addTearDown(app.dispose);
      // Told while the regeneration still begins, by its first change.
      late final ProviderSubscription<Object?> page;
      var gone = false;
      page = container.listen<Object?>(chatMessagesProvider, (_, _) {
        if (gone) return;
        gone = true;
        container
          ..invalidate(openWebUiAuthSessionEpochProvider)
          ..read(openWebUiAuthSessionEpochProvider);
      });
      addTearDown(page.close);
      final going = app.regenerate(
        RegenerateTurn(
          chatId: chatId,
          messageId: answer,
          model: 'harbor-model',
        ),
      )..ignore();
      await pumpEventQueue();
      check(gone).isTrue();
      // By its own end, not by the clock.
      await isRefused(clock.during(going));
    },
  );

  test('neither goes to somebody else who signs in there', () async {
    await messageMeetsTheEnd();
    await signIn('bob');
    final database = await openedFor('user-bob');
    await outboxEmpties(database);

    check(await draftInTheBox()).isEmpty();
    check(owui.chats.completions).length.equals(1);
    check('${owui.chats.stored[chatId]}').not((it) => it.contains('fly'));
  });
}
