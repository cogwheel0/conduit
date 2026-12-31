import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/features/notifications/services/notification_tap_router.dart';
import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authStatusProvider;
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart'
    show conversationSelectionTimeoutProvider;
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart'
    show conversationSelectionProvider;
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:drift/drift.dart' show ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_time.dart';
import '../../support/saved_accounts.dart';
import 'support/chat_stubs.dart';

OpenWebUiAccountEntry _entry(
  String id, {
  bool active = false,
  bool hasSession = true,
}) => OpenWebUiAccountEntry(
  account: OpenWebUiAccount(id: id, serverId: '$id-server', userId: 'u'),
  server: OpenWebUiServer(
    id: '$id-server',
    name: id,
    endpoints: [OpenWebUiEndpoint(id: 'lan', url: 'https://$id.example')],
  ),
  summary: const OpenWebUiAccountSummary(name: 'Ada'),
  isActive: active,
  hasSession: hasSession,
);

const _hermesHome = HermesConnectionProfile(
  id: 'conn-home',
  name: 'Home',
  documentTrustPrincipalId: 'p-home',
);

const _hermesWork = HermesConnectionProfile(
  id: 'conn-work',
  name: 'Work',
  documentTrustPrincipalId: 'p-work',
);

/// Which kind of account owns the Chats tab, which a test can change.
final _primaryKind = NotifierProvider<_PrimaryKind, PrimaryAccountKind>(
  () => _PrimaryKind(PrimaryAccountKind.openWebUi),
);

final class _PrimaryKind extends Notifier<PrimaryAccountKind> {
  _PrimaryKind(this.initial);

  final PrimaryAccountKind initial;

  @override
  PrimaryAccountKind build() => initial;

  void set(PrimaryAccountKind kind) => state = kind;
}

/// The LibreChat account in use, which a fake switch moves.
final _libreChatAccount = NotifierProvider<_LibreChatInUse, LibreChatAccount?>(
  () => _LibreChatInUse(null),
);

final class _LibreChatInUse extends Notifier<LibreChatAccount?> {
  _LibreChatInUse(this.initial);

  final String? initial;

  @override
  LibreChatAccount? build() => initial == null ? null : _libreChat(initial!);

  void use(String id) => state = _libreChat(id);
}

/// The chats database of the LibreChat account in use, which a test opens.
final _libreChatDb = NotifierProvider<_LibreChatDb, AppDatabase?>(
  _LibreChatDb.new,
);

final class _LibreChatDb extends Notifier<AppDatabase?> {
  @override
  AppDatabase? build() => null;

  void open(AppDatabase db) => state = db;
}

/// A LibreChat session that stays loading, unless it is [state0] when it is
/// first read.
final class _LibreChatSession extends LibreChatSessionController {
  _LibreChatSession(this.state0);

  LibreChatSessionState? state0;

  @override
  Future<LibreChatSessionState> build() {
    final first = state0;
    state0 = null;
    return first == null
        ? Completer<LibreChatSessionState>().future
        : Future.value(first);
  }
}

LibreChatAccount _libreChat(String id) => LibreChatAccount(
  id: id,
  server: const LibreChatServer(baseUrl: 'https://chat.example'),
  userId: 'u-$id',
);

/// The active account's auth status, which a test can change.
final _authStatus = NotifierProvider<_AuthStatus, AuthStatus>(
  () => _AuthStatus(AuthStatus.authenticated),
);

final class _AuthStatus extends Notifier<AuthStatus> {
  _AuthStatus(this.initial);

  final AuthStatus initial;

  @override
  AuthStatus build() => initial;

  void set(AuthStatus status) => state = status;
}

/// The settled active account, which a fake switch moves.
class _SettledAccount extends SettledActiveAccountId {
  _SettledAccount(this.initial);

  final String? initial;

  @override
  String? build() => initial;

  void settle(String? accountId) => state = accountId;
}

/// Answers switches from [results], in order, and records them.
class _FakeAccounts extends Fake implements OpenWebUiAccountsController {
  _FakeAccounts(this.results, {required this.onSwitched});

  final List<OpenWebUiAccountChangeResult> results;
  final void Function(String accountId) onSwitched;
  final List<(String, bool)> switches = [];

  /// While set, a switch waits for it.
  Completer<void>? gate;

  @override
  Future<OpenWebUiAccountChangeResult> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) async {
    switches.add((accountId, force));
    await gate?.future;
    final result = results.removeAt(0);
    if (result == OpenWebUiAccountChangeResult.done ||
        result == OpenWebUiAccountChangeResult.needsSignIn) {
      onSwitched(accountId);
    }
    return result;
  }
}

class _ThrowingAccounts extends Fake implements OpenWebUiAccountsController {
  @override
  Future<OpenWebUiAccountChangeResult> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) async => throw StateError('storage');
}

/// Records what the router asked the screen to do.
class _RecordingNavigator implements NotificationTapNavigator {
  final List<String> calls = [];
  bool confirmAnswer = true;
  bool hermesSwitchSucceeds = true;

  /// What handing the Chats tab to Open WebUI answers, in order.
  List<PrimarySwitchResult> primaryResults = [];
  void Function(String accountId) onPrimaryDone = (_) {};
  final List<(String, bool)> primarySwitches = [];

  /// What handing the Chats tab to LibreChat answers, in order.
  List<PrimarySwitchResult> libreChatResults = [];
  void Function(String accountId) onLibreChatDone = (_) {};
  final List<(String, bool)> libreChatSwitches = [];

  @override
  Future<PrimarySwitchResult> useLibreChatForChats(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  }) async {
    libreChatSwitches.add((accountId, force));
    // As the switcher does: a switch waits its turn behind the ones queued
    // before it, then asks whether the account it was asked over is still
    // in charge.
    if (force) await forcedTurn?.future;
    if (!(stillFrom?.call() ?? true)) throw const AccountChangeSuperseded();
    final result = libreChatResults.removeAt(0);
    if (result == PrimarySwitchResult.done) onLibreChatDone(accountId);
    return result;
  }

  @override
  Future<PrimarySwitchResult> useOpenWebUiForChats(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  }) async {
    primarySwitches.add((accountId, force));
    if (force) await forcedTurn?.future;
    if (!(stillFrom?.call() ?? true)) throw const AccountChangeSuperseded();
    final result = primaryResults.removeAt(0);
    if (result == PrimarySwitchResult.done) onPrimaryDone(accountId);
    return result;
  }

  /// When set, the confirmation waits for it, as the dialog waits for the
  /// person.
  Completer<bool>? confirmGate;

  /// When set, a forced switch's turn waits for it, as one queued behind
  /// another switch does.
  Completer<void>? forcedTurn;

  /// When set, something half written is in the way until it completes.
  Completer<void>? wayGate;

  @override
  Future<void>? untilWayClear() => wayGate?.future;

  @override
  Future<bool> confirmSwitchStopsReply() async {
    calls.add('confirm');
    return confirmGate?.future ?? confirmAnswer;
  }

  @override
  void openSignIn() => calls.add('sign-in');

  @override
  void showOwnSignIn() => calls.add('own-sign-in');

  @override
  Future<bool> useHermesConnection(String connectionId) async {
    calls.add('use-hermes:$connectionId');
    return hermesSwitchSucceeds;
  }

  @override
  void showTargetUnavailable() => calls.add('unavailable');

  @override
  void showChatGone(ChatGone why) => calls.add('gone:${why.name}');

  /// What is chosen; [chooseNext] is, once it has been asked as the tap comes.
  Object? _choice;
  Object? chooseNext;

  @override
  Object? chatChoice() {
    final now = _choice;
    _choice = chooseNext;
    return now;
  }

  @override
  void showError() => calls.add('error');

  final List<String> pages = [];

  /// As the app's: `page` in [pages] once the chat's page is shown, `left` once it is
  /// gone with nothing opened.
  @override
  Future<void> openServerChat(
    ChatOpening chat, {
    required Future<String?> Function(ChatOpenAttempt page) ready,
    required bool Function() wanted,
    PrimaryAccountRef? account,
  }) async {
    var shown = false;
    final opened = await openings().open(
      chat,
      wanted: wanted,
      account: account,
      onShown: () {
        if (!shown) pages.add('page');
        shown = true;
      },
      attempt: (page) async {
        final id = await ready(page);
        if (id == null) return ChatOpenTry.overtaken;
        calls.add(
          chat.kind == ChatOpeningKind.libreChat ? 'librechat:$id' : 'chat:$id',
        );
        this.wanted = wanted;
        return ChatOpenTry.opened;
      },
    );
    if (shown && opened != ChatOpenTry.opened) pages.add('left');
  }

  late ChatOpenings Function() openings;

  bool Function()? wanted;

  @override
  void openChannel(String channelId, {String? threadId}) => calls.add(
    threadId == null ? 'channel:$channelId' : 'channel:$channelId/$threadId',
  );

  @override
  Future<void> openHermesSession(
    String sessionId, {
    required String connectionId,
    required String title,
  }) async => calls.add('hermes-session:$connectionId/$sessionId:$title');

  @override
  void openHermesJobs() => calls.add('hermes-jobs');

  @override
  void openOpenWebUiScheduledTask(String taskId, {required String accountId}) =>
      calls.add('task:$taskId/$accountId');

  @override
  void openCalendarEvent(
    String eventId, {
    required int startAtNs,
    required String accountId,
  }) => calls.add('event:$eventId@$startAtNs/$accountId');

  @override
  Future<void> openDirectConversation(
    String conversationId, {
    required String title,
  }) async => calls.add('direct:$conversationId');
}

void main() {
  late _RecordingNavigator navigator;
  late _SettledAccount settled;
  late _FakeAccounts accounts;
  late ProviderContainer container;

  String? settledAccount() => container.read(settledActiveAccountIdProvider);

  /// As a switch does: the last account's chat closes, and what still loads
  /// for it ends.
  void closesOpenChat() {
    container.read(hermesSessionNavigationEpochProvider.notifier).bump();
    container.read(conversationSelectionProvider.notifier).cancelForAccount();
  }

  void openLibreChatChats() {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    container.read(_libreChatDb.notifier).open(db);
  }

  NotificationTapRouter build({
    String activeAccountId = 'acct-1',
    List<OpenWebUiAccountChangeResult> results = const [],
    OpenWebUiAccountsController? controller,
    String? activeHermesId = 'conn-home',
    bool hermesEnabled = true,
    bool libreChat = false,
    String? activeLibreChatId,
    bool libreChatChatsOpen = true,
    LibreChatSessionState? libreChatSession,
    List<PrimarySwitchResult> primaryResults = const [],
    List<PrimarySwitchResult> libreChatResults = const [],
    Set<String> signedOut = const {},
    AuthStatus authStatus = AuthStatus.authenticated,
    AppDatabase? chats,
    ChatDatabaseRepository? repository,
    ({String chatId, String sessionId})? asking,
    bool asksFirst = false,
  }) {
    navigator = _RecordingNavigator()
      ..openings = () => container.read(chatOpeningProvider.notifier);
    settled = _SettledAccount(activeAccountId);
    accounts = _FakeAccounts(
      List.of(results),
      onSwitched: (id) {
        closesOpenChat();
        settled.settle(id);
      },
    );
    navigator
      ..primaryResults = List.of(primaryResults)
      ..libreChatResults = List.of(libreChatResults)
      // As the switcher does: LibreChat owns the Chats tab, with the account
      // in use.
      ..onLibreChatDone = (id) {
        closesOpenChat();
        container.read(_primaryKind.notifier).set(PrimaryAccountKind.libreChat);
        container.read(_libreChatAccount.notifier).use(id);
      }
      // As the switcher does: Open WebUI owns the Chats tab again, with the
      // account in use.
      ..onPrimaryDone = (id) {
        closesOpenChat();
        container.read(_primaryKind.notifier).set(PrimaryAccountKind.openWebUi);
        settled.settle(id);
      };
    final routerProvider = Provider<NotificationTapRouter>(
      (ref) => NotificationTapRouter(
        ref,
        navigator,
        settleTimeout: const Duration(milliseconds: 200),
      ),
    );
    container = ProviderContainer(
      overrides: [
        settledActiveAccountIdProvider.overrideWith(() => settled),
        activeConversationProvider.overrideWith(() => OpenChatStub(null)),
        if (repository != null)
          chatDatabaseRepositoryProvider.overrideWithValue(repository),
        if (chats != null)
          chatDatabaseRepositoryProvider.overrideWithValue(
            ChatDatabaseRepository(
              openWebUiDatabase: chats,
              directLocalDatabase: chats,
            ),
          ),
        openWebUiAccountsProvider.overrideWith(
          (ref) async => [
            for (final id in ['acct-1', 'acct-2'])
              _entry(
                id,
                active: activeAccountId == id,
                hasSession: !signedOut.contains(id),
              ),
          ],
        ),
        // What a chat's page listens to.
        isOnlineProvider.overrideWithValue(true),
        activeAccountHolderProvider.overrideWithBuild((_, _) => 0),
        hermesApiServiceProvider.overrideWithValue(null),
        accountSwitchAsksProvider.overrideWithValue(() => asksFirst),
        openWebUiAccountsControllerProvider.overrideWithValue(
          controller ?? accounts,
        ),
        optimizedStorageServiceProvider.overrideWithValue(
          SavedAccounts(const ['acct-1', 'acct-2']),
        ),
        hermesConnectionsProvider.overrideWithValue([_hermesHome, _hermesWork]),
        hermesActiveConnectionIdProvider.overrideWithValue(activeHermesId),
        hermesEnabledProvider.overrideWithValue(hermesEnabled),
        openTemporaryChatHermesSessionProvider.overrideWithValue(asking),
        authStatusProvider.overrideWith((ref) => ref.watch(_authStatus)),
        _authStatus.overrideWith(() => _AuthStatus(authStatus)),
        primaryAccountKindProvider.overrideWith(
          (ref) => ref.watch(_primaryKind),
        ),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => ref.watch(_libreChatAccount),
        ),
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef(
            ref.watch(_primaryKind),
            ref.watch(_primaryKind) == PrimaryAccountKind.libreChat
                ? ref.watch(_libreChatAccount)?.id
                : ref.watch(settledActiveAccountIdProvider),
          ),
        ),
        _libreChatAccount.overrideWith(
          () => _LibreChatInUse(activeLibreChatId),
        ),
        libreChatDatabaseProvider.overrideWith(
          (ref) => ref.watch(_libreChatDb),
        ),
        libreChatSessionProvider.overrideWith(
          () => _LibreChatSession(libreChatSession),
        ),
        _primaryKind.overrideWith(
          () => _PrimaryKind(
            libreChat
                ? PrimaryAccountKind.libreChat
                : PrimaryAccountKind.openWebUi,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    // Built before a fake switch moves it.
    container.read(settledActiveAccountIdProvider);
    if (libreChatChatsOpen) openLibreChatChats();
    return container.read(routerProvider);
  }

  NotificationTap tap(
    NotificationKind kind,
    String sourceId, {
    String? scope,
    String? thread,
  }) => NotificationTap(
    kind: kind,
    sourceId: sourceId,
    scope: scope,
    thread: thread,
  );

  /// Opens the chat of [tapped], whose account never gets ready: its page waits
  /// as long as the chat might take, then says so with Retry.
  Future<void> neverReady(
    NotificationTapRouter router,
    NotificationTap tapped,
  ) async {
    final opening = router.openTap(tapped);
    ChatOpening? page() => container.read(chatOpeningProvider);
    await Future<void>.delayed(const Duration(seconds: 29));
    check(page()).isNotNull().has((it) => it.failure, 'failure').isNull();
    await Future<void>.delayed(const Duration(seconds: 2));
    check(page()).isNotNull()
      ..has((it) => it.failure, 'failure').isNotNull()
      ..has((it) => it.again, 'again').isTrue();
    check(navigator.calls).isEmpty();
    container.read(chatOpeningProvider.notifier).leave();
    await opening;
    check(navigator.pages).deepEquals(['page', 'left']);
  }

  group('Open WebUI', () {
    test('a chat in the active account opens without switching', () async {
      final router = build(
        results: [OpenWebUiAccountChangeResult.alreadyActive],
      );
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'c1', scope: 'owui:acct-1'),
      );
      check(navigator.calls).deepEquals(['chat:c1']);
      check(navigator.pages).isEmpty();
    });

    // The chat list never holds a temporary chat, and no server is asked for
    // one that was left.
    test('a chat with a local id opens under the id it goes by now, or is '
        'said to be gone', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.chatsDao.upsertServerChat(
        rows: storedChatRows('kiln-log'),
      );
      await db.syncMetaDao.setChatRemapTarget('local:kiln', 'kiln-log');
      Future<List<String>> opened(String chatId) async {
        final router = build(
          results: [OpenWebUiAccountChangeResult.alreadyActive],
          chats: db,
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, chatId, scope: 'owui:acct-1'),
        );
        return navigator.calls;
      }

      check(await opened('local:kiln')).deepEquals(['chat:kiln-log']);
      check(await opened('local:s1:harbour')).deepEquals(['gone:temporary']);
    });

    fakeTimeTest('a chat with a local id waits for the account\'s storage as '
        'long as any other', () async {
      final store = AppDatabase(NativeDatabase.memory());
      final router = build(
        results: [OpenWebUiAccountChangeResult.alreadyActive],
        repository: ChatDatabaseRepository(
          openWebUiDatabase: null,
          directLocalDatabase: store,
        ),
      );
      final opening = router.openTap(
        tap(
          NotificationKind.chatCompletion,
          'local:tides',
          scope: 'owui:acct-1',
        ),
      );
      await Future<void>.delayed(
        container.read(conversationSelectionTimeoutProvider) * 0.9,
      );
      check(navigator.calls).isEmpty();
      (container.read(activeConversationProvider.notifier) as OpenChatStub)
          .open('local:tides');
      await opening;
      check(navigator.calls).deepEquals(['chat:local:tides']);
    });

    test('a chat still being looked up does not open over one chosen, or '
        'tapped, since', () async {
      final reads = ReadHook();
      final db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      addTearDown(db.close);
      for (final id in ['local:kiln', 'local:tides']) {
        await db.chatsDao.upsertServerChat(rows: storedChatRows(id));
      }
      Future<void> open(NotificationTapRouter router, String chatId) =>
          router.openTap(
            tap(NotificationKind.chatCompletion, chatId, scope: 'owui:acct-1'),
          );
      NotificationTapRouter router() => build(
        results: List.filled(3, OpenWebUiAccountChangeResult.alreadyActive),
        chats: db,
      );

      final chosen = router();
      reads.onRead = container
          .read(conversationSelectionProvider.notifier)
          .cancel;
      await open(chosen, 'local:kiln');
      reads.onRead = null;
      check(navigator.calls).isEmpty();

      final tapped = router();
      await Future.wait([
        open(tapped, 'local:kiln'),
        open(tapped, 'local:tides'),
      ]);
      check(navigator.calls).deepEquals(['chat:local:tides']);

      // The chat may still be loading when a channel's is tapped.
      check(navigator.wanted!()).isTrue();
      await tapped.openTap(
        tap(NotificationKind.channelMessage, 'ch-9', scope: 'owui:acct-1'),
      );
      check(navigator.wanted!()).isFalse();
    });

    fakeTimeTest('a channel whose account is still settling does not open '
        'over a notification tapped since', () async {
      final router = build(
        activeAccountId: 'acct-2',
        results: [
          OpenWebUiAccountChangeResult.alreadyActive,
          OpenWebUiAccountChangeResult.alreadyActive,
        ],
      );
      final older = router.openTap(
        tap(NotificationKind.channelMessage, 'ch-9', scope: 'owui:acct-1'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      settled.settle('acct-1');
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'c1', scope: 'owui:acct-1'),
      );
      await older;
      check(navigator.calls).deepEquals(['chat:c1']);
    });

    test('another account is switched to, with the chat\'s page there at '
        'once, then the chat opens', () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      accounts.gate = Completer();
      final opening = router.openTap(
        tap(NotificationKind.replyFailed, 'c2', scope: 'owui:acct-2'),
      );
      await pumpEventQueue();
      check(navigator.pages).deepEquals(['page']);
      check(navigator.calls).isEmpty();
      accounts.gate!.complete();
      await opening;
      check(container.read(chatOpeningProvider)).isNull();
      check(accounts.switches).deepEquals([('acct-2', false)]);
      check(settledAccount()).equals('acct-2');
      check(navigator.calls).deepEquals(['chat:c2']);
    });

    fakeTimeTest('New Chat, or another account, while the account is still '
        'being switched to: the chat opens no more', () async {
      for (final account in [false, true]) {
        final router = build(
          controller: _FakeAccounts([
            OpenWebUiAccountChangeResult.done,
          ], onSwitched: (_) {}),
        );
        final opening = router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        await Future<void>.delayed(const Duration(seconds: 1));
        check(container.read(chatOpeningProvider)).isNotNull();
        account
            ? settled.settle('acct-3')
            : container.read(conversationSelectionProvider.notifier).cancel();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(container.read(chatOpeningProvider)).isNull();
        await opening;
        settled.settle('acct-2');
        await Future<void>.delayed(const Duration(seconds: 5));
        check(navigator.calls).isEmpty();
      }
    });

    fakeTimeTest('tapped again while its account is still being switched to, '
        'or once that failed: the chat opens, and once', () async {
      for (final failed in [false, true]) {
        final router = build(
          controller: _FakeAccounts([
            for (var i = 0; i < 3; i++) OpenWebUiAccountChangeResult.done,
          ], onSwitched: (_) {}),
        );
        final tapped = tap(
          NotificationKind.chatCompletion,
          'c2',
          scope: 'owui:acct-2',
        );
        final first = router.openTap(tapped);
        await Future<void>.delayed(Duration(seconds: failed ? 31 : 1));
        check(container.read(chatOpeningProvider)).isNotNull();
        final second = router.openTap(tapped);
        await Future<void>.delayed(const Duration(seconds: 1));
        check(container.read(chatOpeningProvider)).isNotNull();
        settled.settle('acct-2');
        await Future.wait([first, second]);
        check(navigator.calls).deepEquals(['chat:c2']);
        check(container.read(chatOpeningProvider)).isNull();
      }
    });

    test('something half written is waited for before the account is switched, '
        'and only the last notification tapped then opens', () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      navigator.wayGate = Completer();
      final first = router.openTap(
        tap(NotificationKind.chatCompletion, 'c1', scope: 'owui:acct-1'),
      );
      final last = router.openTap(
        tap(NotificationKind.replyFailed, 'c2', scope: 'owui:acct-2'),
      );
      await pumpEventQueue();
      check(accounts.switches).isEmpty();
      check(navigator.calls).isEmpty();

      navigator.wayGate!.complete();
      await Future.wait([first, last]);
      check(accounts.switches).deepEquals([('acct-2', false)]);
      check(navigator.calls).deepEquals(['chat:c2']);
    });

    test('a notification that waits gives way to a link opened after it, and '
        'to another chat chosen meanwhile', () async {
      for (final link in [true, false]) {
        final router = build();
        navigator.wayGate = Completer();
        if (!link) {
          navigator
            ..chooseNext = 'chosen';
        }
        final opening = router.openTap(
          tap(NotificationKind.chatCompletion, 'c1', scope: 'owui:acct-1'),
        );
        await pumpEventQueue();
        if (link) container.read(frontRequestsProvider).ask();
        navigator.wayGate!.complete();
        await opening;
        check(because: '$link', accounts.switches).isEmpty();
        check(because: '$link', navigator.calls).isEmpty();
      }
    });

    test('a channel message opens its channel', () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      await router.openTap(
        tap(NotificationKind.channelMessage, 'ch-9', scope: 'owui:acct-2'),
      );
      check(navigator.calls).deepEquals(['channel:ch-9']);
    });

    test('a scheduled task opens that task in its account', () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      await router.openTap(
        tap(NotificationKind.scheduledTask, 'auto-1', scope: 'owui:acct-2'),
      );
      check(navigator.calls).deepEquals(['task:auto-1/acct-2']);
    });

    test('a calendar reminder opens its event in its account', () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      await router.openTap(
        tap(
          NotificationKind.calendarAlert,
          'calendar:event-1:5',
          scope: 'owui:acct-2',
        ),
      );
      check(accounts.switches).deepEquals([('acct-2', false)]);
      // The occurrence the reminder was for, in its own account.
      check(navigator.calls).deepEquals(['event:event-1@5/acct-2']);
    });

    test('a reply in a channel thread opens the channel at that thread',
        () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      await router.openTap(
        tap(
          NotificationKind.channelMessage,
          'ch-9',
          scope: 'owui:acct-2',
          thread: 'm-40',
        ),
      );
      check(navigator.calls).deepEquals(['channel:ch-9/m-40']);
    });

    test('a reply in the way asks first; keeping it stays put', () async {
      final router = build(
        results: [OpenWebUiAccountChangeResult.blockedByActiveReply],
        asksFirst: true,
      );
      navigator.confirmAnswer = false;
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
      );
      // No page behind the question.
      check(navigator.pages).isEmpty();
      check(accounts.switches).deepEquals([('acct-2', false)]);
      check(navigator.calls).deepEquals(['confirm']);
      check(settledAccount()).equals('acct-1');
    });

    test('agreeing to stop the reply switches with force', () async {
      final router = build(
        results: [
          OpenWebUiAccountChangeResult.blockedByActiveReply,
          OpenWebUiAccountChangeResult.done,
        ],
      );
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
      );
      check(accounts.switches)
          .deepEquals([('acct-2', false), ('acct-2', true)]);
      check(navigator.calls).deepEquals(['confirm', 'chat:c2']);
    });

    for (final libreChat in [false, true]) {
      test('another account in charge by the time the reply may be stopped: '
          'the yes stops nothing${libreChat ? ', from LibreChat' : ''}',
          () async {
        final router = build(
          libreChat: libreChat,
          activeLibreChatId: libreChat ? 'lc-1' : null,
          results: [OpenWebUiAccountChangeResult.blockedByActiveReply],
          primaryResults: [PrimarySwitchResult.blockedByActiveReply],
        );
        navigator.confirmGate = Completer<bool>();
        final opening = router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        await pumpEventQueue();
        check(navigator.calls).deepEquals(['confirm']);
        container.read(_primaryKind.notifier).set(PrimaryAccountKind.libreChat);
        container.read(_libreChatAccount.notifier).use('lc-2');
        navigator.confirmGate!.complete(true);
        await opening;

        // The forced pick is not taken up, and nothing more is said.
        check(accounts.switches.where((change) => change.$2)).isEmpty();
        check(navigator.calls).deepEquals(['confirm']);
      });
    }

    test('an account picked after the tap has the chats', () async {
      final router = build(
        results: List.filled(2, OpenWebUiAccountChangeResult.done),
      );
      final opening = router.openTap(
        tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
      );
      final picked = container
          .read(primaryAccountSwitcherProvider)
          .switchOpenWebUi('acct-1');
      await Future.wait([opening, picked]);
      check(accounts.switches)
          .deepEquals([('acct-2', false), ('acct-1', false)]);
      check(settledAccount()).equals('acct-1');
    });

    // On fake time: the overtaken switch waits out the settlement timeout.
    fakeTimeTest(
      'an account that needs a sign-in opens it, not the chat',
      () async {
        final router = build(
          results: [OpenWebUiAccountChangeResult.needsSignIn],
          authStatus: AuthStatus.unauthenticated,
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.calls).deepEquals(['sign-in']);

        // A switch another sign-in overtook says the same, but acct-2 never
        // came into use: the signed-out account in use gets no sign-in.
        final overtaken = build(
          controller: _FakeAccounts([
            OpenWebUiAccountChangeResult.needsSignIn,
          ], onSwitched: (_) {}),
          authStatus: AuthStatus.unauthenticated,
        );
        await neverReady(
          overtaken,
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
      },
    );

    test('a removed account says so and switches nowhere', () async {
      final router = build();
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'c3', scope: 'owui:gone'),
      );
      check(accounts.switches).isEmpty();
      check(navigator.calls).deepEquals(['unavailable']);
    });

    test('a failed switch says so', () async {
      final router = build(controller: _ThrowingAccounts());
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
      );
      check(navigator.calls).deepEquals(['error']);
      check(navigator.pages).deepEquals(['page', 'left']);
    });

    fakeTimeTest('a switch that never settles opens nothing, and says '
        'so', () async {
      NotificationTapRouter stuck() => build(
        controller: _FakeAccounts([
          OpenWebUiAccountChangeResult.done,
        ], onSwitched: (_) {}),
      );
      await neverReady(
        stuck(),
        tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
      );
      await stuck().openTap(
        tap(NotificationKind.channelMessage, 'ch-9', scope: 'owui:acct-2'),
      );
      check(navigator.calls).deepEquals(['error']);
    });

    group('while LibreChat owns the Chats tab', () {
      test('Open WebUI takes the tab back, then the chat opens', () async {
        final router = build(
          libreChat: true,
          primaryResults: [PrimarySwitchResult.done],
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.primarySwitches).deepEquals([('acct-2', false)]);
        check(accounts.switches).isEmpty();
        check(navigator.calls).deepEquals(['chat:c2']);
      });

      test('a reply in the way asks, then switches with force', () async {
        final router = build(
          libreChat: true,
          primaryResults: [
            PrimarySwitchResult.blockedByActiveReply,
            PrimarySwitchResult.done,
          ],
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.primarySwitches)
            .deepEquals([('acct-2', false), ('acct-2', true)]);
        check(navigator.calls).deepEquals(['confirm', 'chat:c2']);
      });

      test('keeping the reply leaves LibreChat in charge', () async {
        final router = build(
          libreChat: true,
          primaryResults: [PrimarySwitchResult.blockedByActiveReply],
        );
        navigator.confirmAnswer = false;
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.primarySwitches).deepEquals([('acct-2', false)]);
        check(navigator.calls).deepEquals(['confirm']);
      });

      test('an account signed out of opens its sign-in', () async {
        final router = build(
          libreChat: true,
          primaryResults: [PrimarySwitchResult.done],
          signedOut: {'acct-2'},
          authStatus: AuthStatus.unauthenticated,
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.calls).deepEquals(['sign-in']);
      });

      test('a saved session refused once in use opens sign-in', () async {
        final router = build(
          libreChat: true,
          primaryResults: [PrimarySwitchResult.done],
          authStatus: AuthStatus.tokenExpired,
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.calls).deepEquals(['sign-in']);
      });

      test("a server that can't be reached is left to the app", () async {
        final router = build(
          libreChat: true,
          primaryResults: [PrimarySwitchResult.done],
          authStatus: AuthStatus.error,
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        // Its connection-issue page, with a retry, is the app's: no sign-in
        // on top of it, and no chat that can't load.
        check(navigator.calls).isEmpty();
      });

      fakeTimeTest(
        'another account taking over while auth loads opens nothing',
        () async {
          final router = build(
            libreChat: true,
            primaryResults: [PrimarySwitchResult.done],
            authStatus: AuthStatus.loading,
          );
          final opening = router.openTap(
            tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
          );
          // acct-2 is in use, its auth still loading, when acct-1 takes over
          // and is signed in: that must not open acct-2's chat in acct-1.
          await Future<void>.delayed(const Duration(milliseconds: 60));
          settled.settle('acct-1');
          container.read(_authStatus.notifier).set(AuthStatus.authenticated);
          await opening;
          check(navigator.calls).isEmpty();
        },
      );

      fakeTimeTest(
        'LibreChat taking the tab back while auth loads opens nothing',
        () async {
          final router = build(
            libreChat: true,
            primaryResults: [PrimarySwitchResult.done],
            authStatus: AuthStatus.loading,
          );
          final opening = router.openTap(
            tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
          );
          await Future<void>.delayed(const Duration(milliseconds: 60));
          // Parked again, its auth reads as signed out: no sign-in for it.
          container
              .read(_primaryKind.notifier)
              .set(PrimaryAccountKind.libreChat);
          container.read(_authStatus.notifier).set(AuthStatus.unauthenticated);
          await opening;
          check(navigator.calls).isEmpty();
        },
      );

      test('an account gone meanwhile says so', () async {
        final router = build(
          libreChat: true,
          primaryResults: [PrimarySwitchResult.unknownAccount],
        );
        await router.openTap(
          tap(NotificationKind.chatCompletion, 'c2', scope: 'owui:acct-2'),
        );
        check(navigator.calls).deepEquals(['unavailable']);
      });
    });

    test('a tap from before scopes opens in the active account', () async {
      final router = build();
      await router.openTap(tap(NotificationKind.chatCompletion, 'c1'));
      check(accounts.switches).isEmpty();
      check(navigator.calls).deepEquals(['chat:c1']);
    });
  });

  group('Hermes', () {
    test('the connection in use opens the session', () async {
      final router = build();
      await router.openNotification(
        const AppNotification(
          kind: NotificationKind.chatCompletion,
          scope: 'hermes:conn-home',
          title: 'Refactor plan',
          body: 'Done.',
          sourceId: 's-1',
          dedupKey: 'hermes:conn-home|hermes:s-1:t-1',
        ),
      );
      check(navigator.calls)
          .deepEquals(['hermes-session:conn-home/s-1:Refactor plan']);
    });

    test('a session the open temporary chat asks in opens that chat', () async {
      final router = build(
        asking: (chatId: 'local:tides', sessionId: 's-1'),
      );
      for (final session in ['s-1', 's-2']) {
        await router.openTap(
          tap(
            NotificationKind.chatWaiting,
            session,
            scope: 'hermes:conn-home',
          ),
        );
      }
      check(navigator.calls)
          .deepEquals(['direct:local:tides', 'hermes-session:conn-home/s-2:']);
    });

    test('another connection is used first', () async {
      final router = build();
      await router.openTap(
        tap(NotificationKind.chatCompletion, 's-1', scope: 'hermes:conn-work'),
      );
      check(
        navigator.calls,
      ).deepEquals(['use-hermes:conn-work', 'hermes-session:conn-work/s-1:']);
    });

    test('Hermes switched off is turned on through the same flow', () async {
      final router = build(hermesEnabled: false);
      await router.openTap(
        tap(NotificationKind.chatCompletion, 's-1', scope: 'hermes:conn-home'),
      );
      check(navigator.calls.first).equals('use-hermes:conn-home');
    });

    test('a failed connection switch opens nothing', () async {
      final router = build();
      navigator.hermesSwitchSucceeds = false;
      await router.openTap(
        tap(NotificationKind.chatCompletion, 's-1', scope: 'hermes:conn-work'),
      );
      check(navigator.calls).deepEquals(['use-hermes:conn-work']);
    });

    test(
      'a scheduled task opens the jobs page of its own connection',
      () async {
        final router = build();
        await router.openTap(
          tap(
            NotificationKind.scheduledTask,
            'job-1',
            scope: 'hermes:conn-home',
          ),
        );
        check(navigator.calls).deepEquals(['hermes-jobs']);
        // A switch that ends with another connection in use opens nothing.
        navigator.calls.clear();
        await router.openTap(
          tap(
            NotificationKind.scheduledTask,
            'job-1',
            scope: 'hermes:conn-work',
          ),
        );
        check(navigator.calls).deepEquals(['use-hermes:conn-work']);
      },
    );

    test('a removed connection says so', () async {
      final router = build();
      await router.openTap(
        tap(NotificationKind.chatCompletion, 's-1', scope: 'hermes:gone'),
      );
      check(navigator.calls).deepEquals(['unavailable']);
    });
  });

  group('LibreChat', () {
    test('a reply in the account in use opens without switching', () async {
      final router = build(libreChat: true, activeLibreChatId: 'lc-1');
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'conv-1', scope: 'librechat:lc-1'),
      );
      check(navigator.libreChatSwitches).isEmpty();
      check(navigator.calls).deepEquals(['librechat:conv-1']);
    });

    test('with Open WebUI in charge, the tab goes to that account, then the '
        'chat opens', () async {
      final router = build(libreChatResults: [PrimarySwitchResult.done]);
      await router.openTap(
        tap(NotificationKind.replyFailed, 'conv-2', scope: 'librechat:lc-2'),
      );
      check(navigator.libreChatSwitches).deepEquals([('lc-2', false)]);
      check(navigator.calls).deepEquals(['librechat:conv-2']);
    });

    test('a reply in the way asks first; keeping it stays put', () async {
      final router = build(
        libreChat: true,
        activeLibreChatId: 'lc-1',
        libreChatResults: [PrimarySwitchResult.blockedByActiveReply],
      );
      navigator.confirmAnswer = false;
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'conv-2', scope: 'librechat:lc-2'),
      );
      check(navigator.libreChatSwitches).deepEquals([('lc-2', false)]);
      check(navigator.calls).deepEquals(['confirm']);
    });

    for (final signedInAgain in [false, true]) {
    fakeTimeTest(
      'a tap whose chats are still opening waits for them'
      '${signedInAgain ? ', also after signing in again' : ''}',
      () async {
        final router = build(
          libreChat: true,
          activeLibreChatId: 'lc-1',
          libreChatChatsOpen: false,
          libreChatSession: signedInAgain
              ? LibreChatNeedsSignIn(_libreChat('lc-1'))
              : null,
        );
        if (signedInAgain) {
          await container.read(libreChatSessionProvider.future);
          container.invalidate(libreChatSessionProvider);
        }
        final opening = router.openTap(
          tap(
            NotificationKind.chatCompletion,
            'conv-1',
            scope: 'librechat:lc-1',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
        check(navigator.calls).isEmpty();

        openLibreChatChats();
        await opening;
        check(navigator.calls).deepEquals(['librechat:conv-1']);
      },
    );
    }

    fakeTimeTest('an account that needs a sign-in, or chats that never open, '
        'open nothing', () async {
      final signedOut = build(
        libreChat: true,
        activeLibreChatId: 'lc-1',
        libreChatChatsOpen: false,
        libreChatSession: LibreChatNeedsSignIn(_libreChat('lc-1')),
      );
      await signedOut.openTap(
        tap(NotificationKind.chatCompletion, 'conv-1', scope: 'librechat:lc-1'),
      );
      check(navigator.calls).deepEquals(['own-sign-in']);

      final stuck = build(
        libreChat: true,
        activeLibreChatId: 'lc-1',
        libreChatChatsOpen: false,
      );
      await neverReady(
        stuck,
        tap(NotificationKind.chatCompletion, 'conv-1', scope: 'librechat:lc-1'),
      );
    });

    test('a confirmation given after another tap changed the account in '
        'charge switches nothing', () async {
      final router = build(
        libreChat: true,
        activeLibreChatId: 'lc-1',
        libreChatResults: [
          PrimarySwitchResult.blockedByActiveReply,
          PrimarySwitchResult.done,
          PrimarySwitchResult.done,
        ],
      );
      navigator.confirmGate = Completer<bool>();
      final first = router.openTap(
        tap(NotificationKind.chatCompletion, 'conv-2', scope: 'librechat:lc-2'),
      );
      await pumpEventQueue();
      // A second tap takes the tab to another account while the first one
      // asks whether to stop the reply.
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'conv-3', scope: 'librechat:lc-3'),
      );
      navigator.confirmGate!.complete(true);
      await first;

      check(navigator.libreChatSwitches)
          .deepEquals([('lc-2', false), ('lc-3', false)]);
      check(navigator.calls).deepEquals(['confirm', 'librechat:conv-3']);
    });

    test('a forced switch queued behind another tap\'s switch stops at its '
        'turn when the account in charge changed', () async {
      final router = build(
        libreChat: true,
        activeLibreChatId: 'lc-1',
        libreChatResults: [
          PrimarySwitchResult.blockedByActiveReply,
          PrimarySwitchResult.done,
        ],
      );
      navigator
        ..confirmAnswer = true
        ..forcedTurn = Completer<void>();
      final first = router.openTap(
        tap(NotificationKind.chatCompletion, 'conv-2', scope: 'librechat:lc-2'),
      );
      await pumpEventQueue();
      // Confirmed, and queued: another tap's switch takes the tab first.
      container.read(_libreChatAccount.notifier).use('lc-3');
      navigator.forcedTurn!.complete();
      await first;

      check(navigator.libreChatSwitches)
          .deepEquals([('lc-2', false), ('lc-2', true)]);
      // It stopped quietly: no chat opened, no error shown.
      check(navigator.calls).deepEquals(['confirm']);
      check(container.read(_libreChatAccount)?.id).equals('lc-3');
    });

    test('an account no longer here says so', () async {
      final router = build(
        libreChatResults: [PrimarySwitchResult.unknownAccount],
      );
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'conv-2', scope: 'librechat:lc-9'),
      );
      check(navigator.calls).deepEquals(['unavailable']);
    });
  });

  group('Direct and push', () {
    test('a Direct temporary chat that was left is said to be gone', () async {
      final router = build();
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'local:harbour', scope: 'direct'),
      );
      check(navigator.calls).deepEquals(['gone:temporary']);
    });

    test('a Direct reply opens its on-device conversation', () async {
      final router = build();
      await router.openTap(
        tap(NotificationKind.chatCompletion, 'direct-local:1', scope: 'direct'),
      );
      check(navigator.calls).deepEquals(['direct:direct-local:1']);
      check(accounts.switches).isEmpty();
    });

    fakeTimeTest('a test push opens nothing, and a channel tapped before it '
        'still opens', () async {
      final router = build(
        activeAccountId: 'acct-2',
        results: [OpenWebUiAccountChangeResult.alreadyActive],
      );
      final channel = router.openTap(
        tap(NotificationKind.channelMessage, 'ch-9', scope: 'owui:acct-1'),
      );
      await router.openTap(
        tap(NotificationKind.pushTest, 'nonce', scope: 'owui:acct-1'),
      );
      check(navigator.calls).isEmpty();
      settled.settle('acct-1');
      await channel;
      check(navigator.calls).deepEquals(['channel:ch-9']);
    });

    test('a tapped cp/1 push opens in the scope it arrived for', () async {
      final router = build(results: [OpenWebUiAccountChangeResult.done]);
      final opened = await router.openCp1({
        'v': 1,
        'k': 'channel',
        'src': 'owui',
        'ids': {'channel': 'ch-9', 'msg': 'm-42'},
        't': '#general',
        'b': 'hi',
        'ts': 1760000000,
        'dk': 'channel:ch-9:m-42',
      }, scope: 'owui:acct-2');
      check(opened).isTrue();
      check(accounts.switches).deepEquals([('acct-2', false)]);
      check(navigator.calls).deepEquals(['channel:ch-9']);
    });

    test('an invalid cp/1 payload opens nothing', () async {
      final router = build();
      check(await router.openCp1({'v': 2}, scope: 'owui:acct-1')).isFalse();
      check(navigator.calls).isEmpty();
    });
  });

  group('NotificationTap', () {
    const notification = AppNotification(
      kind: NotificationKind.replyFailed,
      scope: 'hermes:conn-home',
      title: 'Plan',
      body: '',
      sourceId: 's-1',
      dedupKey: 'hermes:conn-home|hermes:s-1:t',
      group: 'hermes:s-1',
    );

    test('version 2 round-trips its scope and group', () {
      final payload = NotificationTap.encode(notification);
      check(payload).contains('"v":2');
      check(payload).contains('"kind":"reply_failed"');
      final tap = NotificationTap.tryDecode(payload)!;
      check(tap.kind).equals(NotificationKind.replyFailed);
      check(tap.sourceId).equals('s-1');
      check(tap.scope).equals('hermes:conn-home');
      check(tap.group).equals('hermes:s-1');
    });

    test('version 1 still parses, without a scope', () {
      final tap = NotificationTap.tryDecode(
        '{"kind":"chatCompletion","sourceId":"c1"}',
      )!;
      check(tap.kind).equals(NotificationKind.chatCompletion);
      check(tap.scope).isNull();
    });

    test('version 2 without a valid scope is rejected', () {
      check(
        NotificationTap.tryDecode(
          '{"v":2,"kind":"chat_completion","sourceId":"c1"}',
        ),
      ).isNull();
      check(
        NotificationTap.tryDecode(
          '{"v":2,"kind":"chat_completion","sourceId":"c1","scope":"x"}',
        ),
      ).isNull();
    });

    test('unknown kinds and junk are rejected', () {
      check(NotificationTap.tryDecode('{"kind":"poke","sourceId":"c1"}'))
          .isNull();
      check(NotificationTap.tryDecode('not json')).isNull();
      check(NotificationTap.tryDecode(null)).isNull();
    });
  });
}
