import 'dart:async';
import 'dart:io';

import 'package:conduit/features/chat/services/shared_link_opener.dart';
import 'package:conduit/features/chat/widgets/chat_opening_page.dart';
import 'package:conduit/features/hermes/widgets/hermes_chat_opening_page.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/features/navigation/utils/open_listed_chat.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show ConduitAdaptiveAppBarIconButton;
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:conduit_core/ports/worker_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart' show Scaffold;

import '../../../support/attached_router.dart';
import '../../notifications/support/chat_stubs.dart'
    show ReadHook, storedChatRows;

/// The server of the chat, whichever kind it is: its answer can be held back,
/// or be a failure.
final class _Server {
  int reads = 0;
  Completer<void>? holds;
  Object? fails;

  Future<void> read() async {
    reads++;
    await holds?.future;
    if (fails case final error?) throw error;
  }
}

Conversation _chat(String id, ChatStorageKind storage, {String? title}) =>
    withChatStorageProvenance(
      Conversation(
        id: id,
        title: title ?? 'Ferry times',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
      storage,
    );

/// Open WebUI: a chat is read through the sync engine.
final class _Engine extends SyncEngine {
  _Engine(this.server);

  final _Server server;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> fetchChatNow(
    String chatId, {
    required bool Function(Map<String, dynamic> response) storeIf,
  }) async {
    await server.read();
    return _chat(chatId, ChatStorageKind.openWebUi);
  }
}

final class _LibreChatSync extends Fake implements PrimarySync {
  _LibreChatSync(this.server);

  final _Server server;

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    await server.read();
    return _chat(chatId, ChatStorageKind.libreChat);
  }
}

const _hermes = HermesConfig(
  enabled: true,
  connectionId: 'conn-home',
  baseUrl: 'https://gateway.example',
  apiKey: 'test-key',
);

final class _Gateway extends HermesApiService {
  _Gateway(this.server) : super(config: _hermes);

  final _Server server;

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String sessionId, {
    CancelToken? cancelToken,
  }) async {
    await server.read();
    return const [
      {'role': 'user', 'content': 'When does the ferry leave?'},
    ];
  }
}

final class _HermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => _hermes;
}

final class _Sessions extends HermesSessionsController {
  @override
  Future<List<HermesSessionSummary>> build() async => const [];
}

/// Runs a job at once: no isolate answers on a test's clock.
final class _Inline implements WorkerPort {
  @override
  Future<R> run<Q, R>(WorkerCallback<Q, R> callback, Q message) =>
      Future<R>.sync(() => callback(message));
}

final class _Listed extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

/// Who is in charge: `home`, `work`, or nobody.
final class _InCharge extends Notifier<String?> {
  @override
  String? build() => 'home';

  void set(String? account) => state = account;
}

final _inCharge = NotifierProvider<_InCharge, String?>(_InCharge.new);

final class _Settled extends SettledActiveAccountId {
  @override
  String? build() => ref.watch(_inCharge);
}

final class _NoIsolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

void main() {
  late bool warned;
  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  late _Server server;
  late ProviderContainer container;
  late AppDatabase stored;
  late ReadHook reads;

  /// Another session of whoever is in charge.
  late void Function() signsInAgain;
  late BuildContext list;
  late WidgetRef listRef;

  Future<void> app(WidgetTester tester, ChatOpeningKind kind) async {
    server = _Server();
    reads = ReadHook();
    stored = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    // A query begun on the test's clock never ends once that stands still.
    addTearDown(() => unawaited(stored.close()));
    final device = AppDatabase(NativeDatabase.memory());
    addTearDown(() => unawaited(device.close()));
    final epochs = <String?, Object>{};
    signsInAgain = () {
      epochs.clear();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };
    final libreChat = kind == ChatOpeningKind.libreChat;
    ServerConfig config(String id) =>
        ServerConfig(id: id, name: id, url: 'https://$id.example');
    final workers = WorkerManager(worker: _Inline());
    addTearDown(workers.dispose);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: <Override>[
        ...openWebUiStorageOpenOverrides(database: stored),
        workerManagerProvider.overrideWithValue(workers),
        openWebUiCertifiedDatabaseServerProvider.overrideWithBuild(
          (ref, _) => ref.watch(_inCharge),
        ),
        openWebUiAccountStorageIsolationProvider.overrideWith(_NoIsolation.new),
        directLocalDatabaseProvider.overrideWithValue(device),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
        isOnlineProvider.overrideWithValue(true),
        settledActiveAccountIdProvider.overrideWith(_Settled.new),
        activeAccountHolderProvider.overrideWithBuild((_, _) => 0),
        primaryAccountKindProvider.overrideWithValue(
          libreChat
              ? PrimaryAccountKind.libreChat
              : PrimaryAccountKind.openWebUi,
        ),
        // Open WebUI.
        activeServerProvider.overrideWith((ref) async {
          final id = ref.watch(_inCharge);
          return id == null ? null : config(id);
        }),
        apiServiceProvider.overrideWith((ref) {
          final id = ref.watch(_inCharge);
          return id == null
              ? null
              : ApiService(serverConfig: config(id), workerManager: workers);
        }),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => epochs.putIfAbsent(ref.watch(_inCharge), Object.new),
        ),
        isAuthenticatedProvider2.overrideWith(
          (ref) => ref.watch(_inCharge) != null,
        ),
        authTokenProvider3.overrideWith((ref) => ref.watch(_inCharge)),
        currentUserProvider2.overrideWithValue(null),
        syncEngineProvider.overrideWith(() => _Engine(server)),
        // LibreChat.
        activeLibreChatAccountProvider.overrideWith((ref) {
          final id = ref.watch(_inCharge);
          return id == null
              ? null
              : LibreChatAccount(
                  id: id,
                  server: LibreChatServer(baseUrl: 'https://$id.example'),
                  userId: 'u-$id',
                );
        }),
        libreChatActiveAccountIdProvider.overrideWith(
          (ref) => ref.watch(_inCharge),
        ),
        libreChatDatabaseProvider.overrideWith(
          (ref) => ref.watch(_inCharge) == 'home' ? stored : null,
        ),
        libreChatPrimarySyncProvider.overrideWithValue(_LibreChatSync(server)),
        // Hermes.
        hermesConfigProvider.overrideWith(_HermesConfig.new),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(_inCharge) == 'home' ? 'conn-home' : 'conn-work',
        ),
        hermesApiServiceProvider.overrideWith((ref) => _Gateway(server)),
        hermesSessionsProvider.overrideWith(_Sessions.new),
        modelsProvider.overrideWith(_Models.new),
        conversationsProvider.overrideWith(_Listed.new),
        reviewerModeProvider.overrideWithValue(false),
        authStateManagerProvider.overrideWithBuild(
          (_, _) => const AuthState(status: AuthStatus.unauthenticated),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);

    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
      initialLocation: Routes.profile,
      routes: [
        GoRoute(
          path: Routes.chat,
          // As the app's router has it.
          pageBuilder: (_, _) => NoTransitionPage(
            child: ChatOpeningOver(
              child: Consumer(
                builder: (context, ref, _) {
                  // The sidebar beside the chat has the list, too.
                  list = context;
                  listRef = ref;
                  return Scaffold(
                    body: Text(
                      'open: ${ref.watch(activeConversationProvider)?.id}',
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        GoRoute(
          path: Routes.profile,
          pageBuilder: (_, _) => NoTransitionPage(
            child: Consumer(
              builder: (context, ref, _) {
                list = context;
                listRef = ref;
                return const Text('the list');
              },
            ),
          ),
        ),
        GoRoute(path: Routes.splash, builder: (_, _) => const Text('loading')),
        GoRoute(
          path: Routes.channel,
          pageBuilder: (_, _) => const NoTransitionPage(child: Text('channel')),
        ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: AdaptiveApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      ),
    );
    await tester.pump();
  }

  /// Taps chat [id] in the list.
  void tap(ChatOpeningKind kind, [String id = 'c-1']) => unawaited(
    kind == ChatOpeningKind.hermes
        ? openHermesSessionOnItsPage(
            list,
            HermesSessionSummary(id: id, title: 'Ferry times'),
          )
        : openSidebarConversation(
            list,
            listRef,
            _chat(id, switch (kind) {
              ChatOpeningKind.libreChat => ChatStorageKind.libreChat,
              _ => ChatStorageKind.openWebUi,
            }),
          ),
  );

  Future<void> frames(WidgetTester tester, [int count = 10]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  String opened(ChatOpeningKind kind, [String id = 'c-1']) =>
      kind == ChatOpeningKind.hermes ? 'local:hermes_$id' : id;
  String? open() => container.read(activeConversationProvider)?.id;
  final page = find.text('Connecting...');
  final tryAgain = find.text('Retry');

  for (final kind in ChatOpeningKind.values) {
    group('${kind.name}: a chat that is not on this device', () {
      testWidgets('has its page at once, and opens by itself', (tester) async {
        await app(tester, kind);
        server.holds = Completer<void>();
        tap(kind);
        await frames(tester, 2);
        expect(page, findsOneWidget);
        expect(find.text('Ferry times'), findsOneWidget);
        expect(find.text('the list'), findsNothing);
        await tester.pump(const Duration(seconds: 25));
        expect(page, findsOneWidget);

        server.holds!.complete();
        await frames(tester);
        expect(open(), opened(kind));
        expect(page, findsNothing);
        expect(find.text('open: ${opened(kind)}'), findsOneWidget);
      });

      for (final (what, leave, shows)
          in <(String, FutureOr<void> Function(WidgetTester), String)>[
            (
              'Back',
              (tester) =>
                  tester.tap(find.byType(ConduitAdaptiveAppBarIconButton)),
              'open: null',
            ),
            (
              'another page',
              (_) => NavigationService.router.go('/channel/general'),
              'channel',
            ),
            (
              'New Chat',
              (_) {
                container.read(conversationSelectionProvider.notifier).cancel();
                container.read(activeConversationProvider.notifier).clear();
              },
              'open: null',
            ),
            (
              'another chat, kept on the device',
              (_) => container
                  .read(activeConversationProvider.notifier)
                  .set(_chat('other', ChatStorageKind.directLocal)),
              'open: other',
            ),
            (
              'another account',
              (_) => container.read(_inCharge.notifier).set('work'),
              'open: null',
            ),
            (
              'a sign-out',
              (_) => container.read(_inCharge.notifier).set(null),
              'open: null',
            ),
          ]) {
        testWidgets('$what meanwhile: it opens no more', (tester) async {
          await app(tester, kind);
          server.holds = Completer<void>();
          tap(kind);
          await frames(tester);
          expect(page, findsOneWidget);

          await leave(tester);
          await frames(tester);
          expect(page, findsNothing);
          server.holds!.complete();
          await frames(tester);
          expect(page, findsNothing);
          expect(find.text(shows), findsOneWidget);
          await tester.pump(const Duration(seconds: 31));
          expect(find.text(shows), findsOneWidget);
          expect(server.reads, 1);
        });
      }

      testWidgets('tapped twice is read once; of two chats the last tapped '
          'opens', (tester) async {
        await app(tester, kind);
        final first = server.holds = Completer<void>();
        tap(kind);
        await frames(tester);
        tap(kind);
        await frames(tester);
        expect(server.reads, 1);
        expect(page, findsOneWidget);

        final second = server.holds = Completer<void>();
        tap(kind, 'c-2');
        await frames(tester);
        expect(server.reads, 2);
        second.complete();
        await frames(tester);
        expect(open(), opened(kind, 'c-2'));
        first.complete();
        await frames(tester);
        expect(open(), opened(kind, 'c-2'));
        expect(page, findsNothing);
      });

      testWidgets('its server refusing connections says so with Retry, which '
          'opens it', (tester) async {
        await app(tester, kind);
        server.fails = switch (kind) {
          ChatOpeningKind.openWebUi => DioException.connectionError(
            requestOptions: RequestOptions(path: '/api/v1/chats/c-1'),
            reason: 'refused',
          ),
          ChatOpeningKind.libreChat => const LibreChatApiException(
            message: 'refused',
            unanswered: UnansweredRequest.neverSent,
          ),
          ChatOpeningKind.hermes => const SocketException('refused'),
        };
        tap(kind);
        await frames(tester);
        expect(page, findsNothing);
        expect(
          find.textContaining(
            kind == ChatOpeningKind.hermes
                ? 'Could not load this conversation'
                : "home.example couldn't be reached",
          ),
          findsOneWidget,
        );

        server.fails = null;
        await tester.tap(tryAgain);
        await frames(tester);
        expect(open(), opened(kind));
      });

      // Hermes's client has the limit itself, and its gone sessions go from
      // the list.
      if (kind == ChatOpeningKind.hermes) return;

      testWidgets('its server silent for 30 seconds says so with Retry', (
        tester,
      ) async {
        await app(tester, kind);
        server.holds = Completer<void>();
        addTearDown(server.holds!.complete);
        tap(kind);
        await frames(tester);
        await tester.pump(const Duration(seconds: 29));
        expect(page, findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        await frames(tester);
        expect(page, findsNothing);
        expect(tryAgain, findsOneWidget);

        server.holds = null;
        await tester.tap(tryAgain);
        await frames(tester);
        expect(open(), opened(kind));
      });

      testWidgets('gone from its server says so without Retry, and Back '
          'leaves', (tester) async {
        await app(tester, kind);
        server.holds = Completer<void>();
        final request = RequestOptions(path: '/api/v1/chats/c-1');
        server.fails = kind == ChatOpeningKind.libreChat
            ? LibreChatChatUnavailableException()
            : DioException.badResponse(
                statusCode: 401,
                requestOptions: request,
                response: Response<void>(
                  requestOptions: request,
                  statusCode: 401,
                ),
              );
        tap(kind);
        await frames(tester);
        server.holds!.complete();
        await frames(tester);
        expect(
          find.textContaining("This chat can't be opened"),
          findsOneWidget,
        );
        expect(tryAgain, findsNothing);
        await tester.tap(find.byType(ConduitAdaptiveAppBarIconButton));
        await frames(tester);
        expect(container.read(chatOpeningProvider), isNull);
        expect(find.text('open: null'), findsOneWidget);
      });

      for (final withMessages in [false, true]) {
        testWidgets(
          withMessages
              ? 'is one that is: it opens without a page, as fast as ever'
              : 'also when the list knows its title: it has its page',
          (tester) async {
            await app(tester, kind);
            await tester.runAsync(() async {
              await stored.chatsDao.upsertServerChat(
                rows: storedChatRows('c-1'),
              );
              if (withMessages) return;
              await (stored.update(stored.chats)
                    ..where((row) => row.id.equals('c-1')))
                  .write(const ChatsCompanion(bodySynced: Value(false)));
            });
            server.holds = Completer<void>();
            var paged = false;
            container.listen(chatOpeningProvider, (_, now) {
              paged = paged || now != null;
            });
            tap(kind);
            // The one after the tap.
            await tester.pump();
            expect(find.text('the list'), findsNothing);
            expect(paged, !withMessages);
            expect(open(), withMessages ? 'c-1' : null);
            expect(page, withMessages ? findsNothing : findsOneWidget);
            server.holds!.complete();
            await frames(tester);
            expect(open(), 'c-1');
          },
        );
      }
    });
  }

  for (final kind in [ChatOpeningKind.openWebUi, ChatOpeningKind.libreChat]) {
    for (final link in [false, true]) {
      final how = link ? 'a link to a chat' : 'a chat of the list';
      void ask() => link ? unawaited(openChatById(list, 'c-1')) : tap(kind);

      testWidgets('${kind.name}: $how, left for another page while this device '
          'is searched for it, does not come over that', (tester) async {
        await app(tester, kind);
        reads.onRead = () {
          reads.onRead = null;
          NavigationService.router.go('/channel/general');
        };
        ask();
        await frames(tester);
        expect(find.text('channel'), findsOneWidget);
        await tester.pump(const Duration(seconds: 31));
        expect(find.text('channel'), findsOneWidget);
        expect(open(), isNull);
      });

      testWidgets('${kind.name}: $how gives way to a Hermes chat tapped right '
          'after', (tester) async {
        await app(tester, kind);
        final answers = server.holds = Completer<void>();
        ask();
        tap(ChatOpeningKind.hermes, 's-1');
        await frames(tester);
        expect(page, findsOneWidget);
        answers.complete();
        await frames(tester);
        expect(open(), opened(ChatOpeningKind.hermes, 's-1'));
        expect(page, findsNothing);
      });
    }
  }

  for (final link in [false, true]) {
    testWidgets('a new session of the same person ends the reading: '
        '${link ? 'a link\'s' : 'the list\'s'} page says so with Retry, which '
        'opens it', (tester) async {
      await app(tester, ChatOpeningKind.openWebUi);
      server.holds = Completer<void>();
      link
          ? unawaited(openChatById(list, 'c-1'))
          : tap(ChatOpeningKind.openWebUi);
      await frames(tester);
      expect(page, findsOneWidget);

      signsInAgain();
      await frames(tester);
      expect(page, findsNothing);
      expect(tryAgain, findsOneWidget);
      server.holds = null;
      await tester.tap(tryAgain);
      await frames(tester);
      expect(open(), 'c-1');
      expect(tryAgain, findsNothing);
    });
  }

  testWidgets('the loading page of an account being switched to is no other '
      'page; one opened then is', (tester) async {
    for (final elsewhere in [false, true]) {
      await app(tester, ChatOpeningKind.openWebUi);
      final switched = Completer<bool>();
      ChatOpenTry? outcome;
      unawaited(
        openChatOnItsPage(
          container,
          const ChatOpening(
            kind: ChatOpeningKind.openWebUi,
            id: 'c-1',
            title: 'Ferry times',
          ),
          attempt: (attempt) async {
            attempt.waits();
            return await attempt.entering(() => switched.future)
                ? ChatOpenTry.opened
                : ChatOpenTry.overtaken;
          },
        ).then((value) => outcome = value),
      );
      await frames(tester);
      expect(page, findsOneWidget);

      NavigationService.router.go(Routes.splash);
      await frames(tester);
      expect(find.text('loading'), findsOneWidget);
      if (elsewhere) NavigationService.router.go('/channel/general');
      await frames(tester);
      switched.complete(true);
      await frames(tester);
      expect(outcome, elsewhere ? ChatOpenTry.overtaken : ChatOpenTry.opened);
      expect(find.text(elsewhere ? 'channel' : 'open: null'), findsOneWidget);
    }
  });
}
