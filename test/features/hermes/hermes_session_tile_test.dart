import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:drift/native.dart';
import '../../support/native_database.dart';
import '../../support/attached_router.dart';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show buildHermesVisibleHistoryForTest;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit/features/hermes/widgets/hermes_bot_tile.dart';
import 'package:conduit/features/hermes/widgets/hermes_read_only_session_notice.dart';
import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/features/navigation/providers/chat_back_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:conduit/platform/flutter_secure_key_value_store.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';

void main() {
  test('names the Hermes app a read-only session came from', () {
    check(hermesSessionSourceName('cli')).equals('Hermes CLI');
    check(hermesSessionSourceName(' Telegram ')).equals('Telegram');
    check(hermesSessionSourceName('desktop')).equals('Hermes Desktop');
    // Names Conduit doesn't know stay as Hermes sent them.
    check(hermesSessionSourceName('newchat')).equals('newchat');
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // The plugin mock is process-wide: a Hermes key another file stored would
    // make the Hermes config usable and restore an accountless model here.
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  testWidgets('deleting the active Hermes session clears both bindings', (
    tester,
  ) async {
    final service = _FakeHermesApiService();
    final now = DateTime(2026);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(service),
        activeConversationProvider.overrideWith(
          () => _SeededActiveConversation(
            markNativeHermesConversation(
              Conversation(
                id: 'local:hermes_session-1',
                title: 'Active session',
                createdAt: now,
                updatedAt: now,
                metadata: const {
                  'backend': 'hermes',
                  'hermesSessionId': 'session-1',
                },
              ),
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesActiveSessionProvider.notifier).set('session-1');

    late WidgetRef widgetRef;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, child) {
              widgetRef = ref;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    final db = container.read(directLocalDatabaseProvider);
    final configController = container.read(hermesConfigProvider.notifier);
    final identity = HermesLocalDocumentTrustStore.connectionIdentity(
      endpointIdentity: HermesConfigController.connectionEndpoint(service.config.baseUrl)!,
      principalId: configController.documentTrustPrincipalId(),
    );
    await pumpDatabaseOperation(tester, () async {
      for (final scope in ['hermes:$identity', 'hermes:other-connection']) {
        await db.composerDraftsDao.saveDraft(scope: scope, chatId: 'local:hermes_session-1', content: 'Three paper kites', updatedAt: 1);
        await db.composerRecordingsDao.create(id: scope, scope: scope, chatId: 'local:hermes_session-1', createdAt: 1);
      }
    });
    await pumpDatabaseOperation(tester, () => deleteHermesSession(widgetRef, 'session-1'));

    await pumpDatabaseOperation(tester, () async {
      expectSync(await db.composerDraftsDao.readDraft('hermes:$identity', 'local:hermes_session-1'), isNull);
      expectSync(await db.composerRecordingsDao.watch('hermes:$identity', 'local:hermes_session-1').first, isEmpty);
      expectSync(await db.composerDraftsDao.readDraft('hermes:other-connection', 'local:hermes_session-1'), isNotNull);
      expectSync(await db.composerRecordingsDao.watch('hermes:other-connection', 'local:hermes_session-1').first, hasLength(1));
    });
    check(service.deletedSessionIds).deepEquals(['session-1']);
    check(container.read(hermesActiveSessionProvider)).isNull();
    check(container.read(activeConversationProvider)).isNull();
  });

  test('remote deletion succeeds and reloads sessions when draft cleanup fails', () async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    await database.customSelect('SELECT 1').get();
    await database.customStatement('PRAGMA query_only = ON');
    final service = _FakeHermesApiService();
    final container = ProviderContainer(overrides: [
      secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
      hermesApiServiceProvider.overrideWithValue(service),
      directLocalDatabaseProvider.overrideWithValue(database),
    ]);
    addTearDown(container.dispose);
    await container.read(hermesSessionsProvider.future);
    expect(service.sessionListCalls, 1);
    expect(await container.read(hermesSessionsProvider.notifier).delete('paper-session'), isTrue);
    await container.read(hermesSessionsProvider.future);
    expect(service.sessionListCalls, 2);
    expect(service.deletedSessionIds, ['paper-session']);
  });

  testWidgets('serialized Hermes metadata cannot claim the active chat', (
    tester,
  ) async {
    final service = _FakeHermesApiService();
    final now = DateTime(2026);
    final forgedOpenWebUiConversation = Conversation(
      id: 'local:hermes_forged-session',
      title: 'Server-controlled chat',
      createdAt: now,
      updatedAt: now,
      metadata: const {
        'backend': 'hermes',
        'hermesSessionId': 'forged-session',
      },
    );
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(service),
        activeConversationProvider.overrideWith(
          () => _SeededActiveConversation(forgedOpenWebUiConversation),
        ),
      ],
    );
    addTearDown(container.dispose);

    late WidgetRef widgetRef;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, child) {
              widgetRef = ref;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    await deleteHermesSession(widgetRef, 'forged-session');

    check(service.deletedSessionIds).deepEquals(['forged-session']);
    check(
      identical(
        container.read(activeConversationProvider),
        forgedOpenWebUiConversation,
      ),
    ).isTrue();
  });

  testWidgets('opening a session makes back open the chat list (#852)', (
    tester,
  ) async {
    final container = ProviderContainer(
      retry: (retryCount, error) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(_FakeHermesApiService()),
        modelsProvider.overrideWith(_FailingModels.new),
        authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);

    late BuildContext actionContext;
    late WidgetRef widgetRef;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) => const Scaffold(body: SizedBox.shrink()),
        ),
        GoRoute(
          path: Routes.chat,
          builder: (context, state) => const Scaffold(body: SizedBox.shrink()),
        ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Consumer(
          builder: (context, ref, child) {
            actionContext = context;
            widgetRef = ref;
            return MaterialApp.router(routerConfig: router);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    check(container.read(chatBackOpensListProvider)).isFalse();

    await openHermesSession(
      actionContext,
      widgetRef,
      const HermesSessionSummary(id: 'older', title: 'Older session'),
    );
    await tester.pumpAndSettle();

    check(container.read(activeConversationProvider)?.id)
        .equals('local:hermes_older');
    check(container.read(chatBackOpensListProvider)).isTrue();
  });

  group('sessions owned by another Hermes app', () {
    ProviderContainer ownershipContainer(
      _FakeHermesApiService service, {
      HermesCopiedHistoryStore? copiedHistory,
    }) {
      final container = ProviderContainer(
        retry: (retryCount, error) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
          hermesApiServiceProvider.overrideWithValue(service),
          if (copiedHistory != null)
            hermesCopiedHistoryStoreProvider.overrideWithValue(copiedHistory),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(apiOwnsSessions: true),
          ),
          modelsProvider.overrideWith(_FailingModels.new),
          authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
          reviewerModeProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    Future<(BuildContext, WidgetRef)> pumpRouter(
      WidgetTester tester,
      ProviderContainer container, {
      Widget home = const SizedBox.shrink(),
    }) async {
      late BuildContext actionContext;
      late WidgetRef widgetRef;
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => Scaffold(body: home),
          ),
          GoRoute(
            path: Routes.chat,
            builder: (context, state) => Scaffold(body: home),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Consumer(
            builder: (context, ref, child) {
              actionContext = context;
              widgetRef = ref;
              return MaterialApp.router(
                routerConfig: router,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (actionContext, widgetRef);
    }

    testWidgets('opening one marks it read-only; own sessions stay open', (
      tester,
    ) async {
      final container = ownershipContainer(_FakeHermesApiService());
      final (context, ref) = await pumpRouter(tester, container);

      await openHermesSession(
        context,
        ref,
        const HermesSessionSummary(
          id: 'harbor-notes',
          title: 'Harbor notes',
          source: 'telegram',
        ),
      );
      await openHermesSession(
        context,
        ref,
        const HermesSessionSummary(
          id: 'garden-plan',
          title: 'Garden plan',
          source: 'api_server',
        ),
      );
      await tester.pumpAndSettle();

      check(container.read(hermesReadOnlySessionsProvider))
          .deepEquals({'harbor-notes': 'telegram'});
    });

    Widget noticeOrComposer() => Consumer(
      builder: (context, ref, child) {
        final source = watchHermesReadOnlySessionSource(
          ref,
          ref.watch(activeConversationProvider),
        );
        return source == null
            ? const Text('composer')
            : HermesReadOnlySessionNotice(source: source);
      },
    );

    const harborTranscript = <Map<String, dynamic>>[
      {'id': 11, 'role': 'user', 'content': 'Which tide tables cover it?'},
      {'id': 12, 'role': 'assistant', 'content': 'The north pier tables.'},
    ];

    /// Opens the CLI chat "Harbor notes" read-only, with the notice.
    Future<(BuildContext, WidgetRef)> openForeignChat(
      WidgetTester tester,
      ProviderContainer container,
    ) async {
      final (context, ref) = await pumpRouter(
        tester,
        container,
        home: noticeOrComposer(),
      );
      await openHermesSession(
        context,
        ref,
        const HermesSessionSummary(
          id: 'harbor-notes',
          title: 'Harbor notes',
          source: 'cli',
        ),
      );
      await tester.pumpAndSettle();
      check(find.textContaining('started in Hermes CLI').evaluate()).isNotEmpty();
      return (context, ref);
    }

    /// Pumps until [done], letting native database work run in between.
    Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 2000 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
        await tester.pump(const Duration(milliseconds: 1));
      }
      check(done()).isTrue();
      await tester.pumpAndSettle();
    }

    bool showsCopy(ProviderContainer container) =>
        container.read(activeConversationProvider)?.id ==
        'local:hermes_harbor-notes-copy';

    String connectionIdentityOf(ProviderContainer container) =>
        HermesLocalDocumentTrustStore.connectionIdentity(
          endpointIdentity: HermesConfigController.connectionEndpoint(
            'https://hermes.example',
          )!,
          principalId: container
              .read(hermesConfigProvider.notifier)
              .documentTrustPrincipalId(),
        );

    testWidgets('continue in a copy opens a new session with the transcript', (
      tester,
    ) async {
      final service = _FakeHermesApiService(messages: harborTranscript);
      final container = ownershipContainer(service);
      await openForeignChat(tester, container);

      await tester.tap(find.byKey(const ValueKey('hermes-continue-in-copy')));
      await pumpUntil(tester, () => showsCopy(container));

      // Hermes' fork would end the other app's chat; the copy is a new,
      // untitled session instead, and the original is only read.
      check(service.forkedSessionIds).isEmpty();
      check(service.createdSessionTitles).deepEquals([null]);
      check(service.operationLog.where((op) => op.startsWith('get:')))
          .deepEquals(['get:harbor-notes', 'get:harbor-notes']);
      final copy = container.read(activeConversationProvider);
      check(copy?.id).equals('local:hermes_harbor-notes-copy');
      check(copy?.metadata['hermesSessionId']).equals('harbor-notes-copy');
      check(copy!.messages.map((message) => message.content).toList())
          .deepEquals([
            'Which tide tables cover it?',
            'The north pier tables.',
          ]);
      check(find.text('composer').evaluate()).isNotEmpty();
      // Hermes never stores replayed history, so the copy's earlier
      // messages are saved on this device.
      final saved = await pumpDatabaseOperation(
        tester,
        () => container
            .read(hermesCopiedHistoryStoreProvider)
            .load(
              connectionIdentity: connectionIdentityOf(container),
              sessionId: 'harbor-notes-copy',
            ),
      );
      check(saved).isNotNull().deepEquals(harborTranscript);
    });

    testWidgets('a copy whose earlier messages cannot be saved is removed', (
      tester,
    ) async {
      final service = _FakeHermesApiService(messages: harborTranscript);
      // A database without its cache table refuses every save.
      final brokenDatabase = AppDatabase(NativeDatabase.memory());
      addTearDown(brokenDatabase.close);
      await pumpDatabaseOperation(
        tester,
        () => brokenDatabase.customStatement('DROP TABLE app_cache'),
      );
      final container = ownershipContainer(
        service,
        copiedHistory: HermesCopiedHistoryStore(brokenDatabase),
      );
      await openForeignChat(tester, container);

      await tester.tap(find.byKey(const ValueKey('hermes-continue-in-copy')));
      await pumpUntil(tester, () => service.deletedSessionIds.isNotEmpty);

      check(service.createdSessionTitles).deepEquals([null]);
      check(service.deletedSessionIds).deepEquals(['harbor-notes-copy']);
      check(showsCopy(container)).isFalse();
      check(
        find.text(AppLocalizationsEn().hermesContinueInCopyFailed).evaluate(),
      ).isNotEmpty();
    });

    // Nothing fits when the newest message alone is over the limit: the copy
    // opened blank, its earlier messages gone and never replayed.
    testWidgets('a copy none of whose earlier messages fit is removed', (
      tester,
    ) async {
      final service = _FakeHermesApiService(messages: harborTranscript);
      final container = ownershipContainer(service);
      await openForeignChat(tester, container);
      // Read again by the copy: its newest message alone is over the limit.
      service.messagesById['harbor-notes'] = [
        ...harborTranscript,
        {
          'id': 13,
          'role': 'assistant',
          'content': 'w' * HermesCopiedHistoryStore.maxCopyBytes,
        },
      ];

      await tester.tap(find.byKey(const ValueKey('hermes-continue-in-copy')));
      await pumpUntil(tester, () => service.deletedSessionIds.isNotEmpty);

      check(service.deletedSessionIds).deepEquals(['harbor-notes-copy']);
      check(showsCopy(container)).isFalse();
      check(
        find.text(AppLocalizationsEn().hermesContinueInCopyFailed).evaluate(),
      ).isNotEmpty();
    });

    // Another chat was chosen while the copy was being made, and was still
    // loading: the original still read as open, and the copy replaced it.
    testWidgets('a copy finished after another chat was chosen is removed', (
      tester,
    ) async {
      final service = _FakeHermesApiService(messages: harborTranscript);
      final container = ownershipContainer(service);
      await openForeignChat(tester, container);
      final created = service.createGate = Completer<void>();

      await tester.tap(find.byKey(const ValueKey('hermes-continue-in-copy')));
      await tester.pump();
      // Another chat starts opening: the original is still the active one.
      container.read(hermesSessionNavigationEpochProvider.notifier).bump();
      created.complete();
      await pumpUntil(tester, () => service.deletedSessionIds.isNotEmpty);

      check(service.deletedSessionIds).deepEquals(['harbor-notes-copy']);
      check(showsCopy(container)).isFalse();
    });

    testWidgets('reopening a copy shows its earlier messages first and '
        'replays them', (tester) async {
      final service = _FakeHermesApiService(messages: harborTranscript);
      final container = ownershipContainer(service);
      final (context, ref) = await openForeignChat(tester, container);
      await tester.tap(find.byKey(const ValueKey('hermes-continue-in-copy')));
      await pumpUntil(tester, () => showsCopy(container));
      // The server keeps only the turns sent to the copy.
      service.messagesById['harbor-notes-copy'] = const [
        {'id': 40, 'role': 'user', 'content': 'And the south pier?'},
        {'id': 41, 'role': 'assistant', 'content': 'Posted weekly.'},
      ];

      await pumpDatabaseOperation(
        tester,
        () => openHermesSession(
          context,
          ref,
          const HermesSessionSummary(
            id: 'harbor-notes-copy',
            title: 'Untitled session',
            source: 'api_server',
          ),
        ),
      );
      await tester.pumpAndSettle();

      final reopened = container.read(activeConversationProvider)!;
      check(reopened.id).equals('local:hermes_harbor-notes-copy');
      const expected = [
        'Which tide tables cover it?',
        'The north pier tables.',
        'And the south pier?',
        'Posted weekly.',
      ];
      check(reopened.messages.map((message) => message.content).toList())
          .deepEquals(expected);
      check(
        buildHermesVisibleHistoryForTest(
          reopened.messages,
        ).map((entry) => entry['content']).toList(),
      ).deepEquals(expected);
    });

    testWidgets('deleting a copy drops its saved earlier messages', (
      tester,
    ) async {
      final service = _FakeHermesApiService(messages: harborTranscript);
      final container = ownershipContainer(service);
      final (_, ref) = await openForeignChat(tester, container);
      await tester.tap(find.byKey(const ValueKey('hermes-continue-in-copy')));
      await pumpUntil(tester, () => showsCopy(container));

      await pumpDatabaseOperation(
        tester,
        () => deleteHermesSession(ref, 'harbor-notes-copy'),
      );

      check(service.deletedSessionIds).deepEquals(['harbor-notes-copy']);
      final saved = await pumpDatabaseOperation(
        tester,
        () => container
            .read(hermesCopiedHistoryStoreProvider)
            .load(
              connectionIdentity: connectionIdentityOf(container),
              sessionId: 'harbor-notes-copy',
            ),
      );
      check(saved).isNull();
    });

    testWidgets('continue here forks the session and opens the fork', (
      tester,
    ) async {
      final service = _FakeHermesApiService(messages: harborTranscript)
        ..sessionList = const [
          {
            'id': 'harbor-notes-copy',
            'title': 'Harbor notes #2',
            'source': 'api_server',
          },
        ];
      final container = ownershipContainer(service);
      await openForeignChat(tester, container);
      check(find.text('Continue Here').evaluate()).isNotEmpty();
      check(
        find.textContaining('ends this chat in the other app').evaluate(),
      ).isNotEmpty();

      await tester.tap(find.byKey(const ValueKey('hermes-continue-here')));
      await pumpUntil(tester, () => showsCopy(container));

      // Hermes' fork copies every message into a session the API server
      // owns, so nothing is saved on this device.
      check(service.forkedSessionIds).deepEquals(['harbor-notes']);
      check(service.createdSessionTitles).isEmpty();
      final fork = container.read(activeConversationProvider);
      check(fork?.id).equals('local:hermes_harbor-notes-copy');
      check(fork?.title).equals('Harbor notes #2');
      check(fork!.messages.map((message) => message.content).toList())
          .deepEquals([
            'Which tide tables cover it?',
            'The north pier tables.',
          ]);
      check(find.text('composer').evaluate()).isNotEmpty();
      final saved = await pumpDatabaseOperation(
        tester,
        () => container
            .read(hermesCopiedHistoryStoreProvider)
            .load(
              connectionIdentity: connectionIdentityOf(container),
              sessionId: 'harbor-notes-copy',
            ),
      );
      check(saved).isNull();
    });
  });

  testWidgets(
    'delete completion clears a same-id session opened before DELETE commits',
    (tester) async {
      final deleteGate = Completer<void>();
      final service = _FakeHermesApiService(deleteGate: deleteGate);
      final container = ProviderContainer(
        retry: (retryCount, error) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
          hermesApiServiceProvider.overrideWithValue(service),
          modelsProvider.overrideWith(_FailingModels.new),
          authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
          reviewerModeProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);

      late BuildContext actionContext;
      late WidgetRef widgetRef;
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const Scaffold(body: SizedBox.shrink()),
          ),
          GoRoute(
            path: Routes.chat,
            builder: (context, state) =>
                const Scaffold(body: SizedBox.shrink()),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          // Keep the action ref mounted while navigation replaces the route.
          child: Consumer(
            builder: (context, ref, child) {
              actionContext = context;
              widgetRef = ref;
              return MaterialApp.router(routerConfig: router);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final deletion = deleteHermesSession(widgetRef, 'same-id');
      await service.deleteStarted.future;
      await openHermesSession(
        actionContext,
        widgetRef,
        const HermesSessionSummary(id: 'same-id', title: 'Reopened'),
      );
      await tester.pumpAndSettle();

      check(service.operationLog)
          .deepEquals(['delete-start:same-id', 'get:same-id']);
      check(container.read(hermesActiveSessionProvider)).equals('same-id');
      check(container.read(activeConversationProvider)?.id)
          .equals('local:hermes_same-id');

      deleteGate.complete();
      await deletion;

      check(service.operationLog.last).equals('delete-complete:same-id');
      check(container.read(hermesActiveSessionProvider)).isNull();
      check(container.read(activeConversationProvider)).isNull();
    },
  );

  testWidgets(
    'same-identity rotation during trust purge preserves local session state',
    (tester) async {
      const principalId = '11111111-1111-4111-8111-111111111111';
      const config = HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example/v1',
        apiKey: 'test-key',
      );
      final trustCleanupStarted = Completer<void>();
      final trustCleanupGate = Completer<void>();
      addTearDown(() {
        if (!trustCleanupGate.isCompleted) trustCleanupGate.complete();
      });
      SharedPreferences.setMockInitialValues(<String, Object>{
        PreferenceKeys.hermesEnabled: true,
        PreferenceKeys.hermesBaseUrl: config.baseUrl,
        PreferenceKeys.hermesLocalDocumentTrustPrincipal: principalId,
      });
      final preferences = await FlutterKeyValueStore.load();
      PreferencesStore.debugOverride(
        preferences,
        writeInterceptor: (_, key, value) async {
          if (key == PreferenceKeys.hermesLocalDocumentTrust &&
              !trustCleanupStarted.isCompleted) {
            trustCleanupStarted.complete();
            await trustCleanupGate.future;
          }
          return null;
        },
      );
      HermesLocalDocumentTrustStore.debugResetRuntimeState();
      addTearDown(() {
        HermesLocalDocumentTrustStore.debugResetRuntimeState();
        PreferencesStore.debugReset();
      });

      final connectionIdentity =
          HermesLocalDocumentTrustStore.connectionIdentity(
            endpointIdentity: HermesConfigController.connectionEndpoint(
              config.baseUrl,
            )!,
            principalId: principalId,
          );
      final now = DateTime(2026);
      final originalService = _FakeHermesApiService();
      final builtServices = <_FakeHermesApiService>[];
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
          hermesConfigProvider.overrideWith(
            () => _FixedHermesConfigController(config),
          ),
          hermesApiServiceProvider.overrideWith((ref) {
            final currentConfig = ref.watch(hermesConfigProvider);
            if (!currentConfig.isUsable) return null;
            final service = builtServices.isEmpty
                ? originalService
                : _FakeHermesApiService();
            builtServices.add(service);
            ref.onDispose(service.close);
            return service;
          }),
          activeConversationProvider.overrideWith(
            () => _SeededActiveConversation(
              markNativeHermesConversation(
                Conversation(
                  id: 'local:hermes_cleanup-race',
                  title: 'Deleted remotely',
                  createdAt: now,
                  updatedAt: now,
                  metadata: {
                    'backend': 'hermes',
                    'hermesSessionId': 'cleanup-race',
                    kHermesConnectionIdentityMetadataKey: connectionIdentity,
                  },
                ),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(hermesActiveSessionProvider.notifier).set('cleanup-race');

      late WidgetRef widgetRef;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, child) {
                widgetRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );

      final deletion = deleteHermesSession(widgetRef, 'cleanup-race');
      await trustCleanupStarted.future.timeout(const Duration(seconds: 1));
      check(originalService.operationLog).isEmpty();

      final configController = container.read(hermesConfigProvider.notifier);
      await configController.setEnabled(false);
      check(container.read(hermesApiServiceProvider)).isNull();
      await configController.setEnabled(true);
      final replacementService = container.read(hermesApiServiceProvider);
      check(replacementService).isNotNull();
      check(identical(replacementService, originalService)).isFalse();
      check(container.read(hermesActiveSessionProvider)).equals('cleanup-race');

      trustCleanupGate.complete();
      await deletion.timeout(const Duration(seconds: 1));

      check(originalService.operationLog).isEmpty();
      check(container.read(hermesActiveSessionProvider)).equals('cleanup-race');
      check(container.read(activeConversationProvider)?.id)
          .equals('local:hermes_cleanup-race');
    },
  );

  testWidgets(
    'same-conversation refresh does not cancel an in-flight session open',
    (tester) async {
      final messagesGate = Completer<void>();
      final service = _FakeHermesApiService(messagesGate: messagesGate);
      final now = DateTime(2026);
      final currentConversation = Conversation(
        id: 'current-chat',
        title: 'Current chat',
        createdAt: now,
        updatedAt: now,
        messages: const [],
      );
      final container = ProviderContainer(
        retry: (retryCount, error) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
          hermesApiServiceProvider.overrideWithValue(service),
          modelsProvider.overrideWith(_FailingModels.new),
          authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
          reviewerModeProvider.overrideWithValue(false),
          activeConversationProvider.overrideWith(
            () => _SeededActiveConversation(currentConversation),
          ),
        ],
      );
      addTearDown(container.dispose);

      late BuildContext actionContext;
      late WidgetRef widgetRef;
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => Consumer(
              builder: (context, ref, child) {
                actionContext = context;
                widgetRef = ref;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
          GoRoute(
            path: Routes.chat,
            builder: (context, state) =>
                const Scaffold(body: SizedBox.shrink()),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      final opening = openHermesSession(
        actionContext,
        widgetRef,
        const HermesSessionSummary(id: 'session-1', title: 'Saved session'),
      );
      await service.messagesStarted.future;

      // Read markers, streaming deltas, and server refreshes all republish the
      // same selected conversation through set(). They must not look like a
      // user navigation away from this pending session open.
      container
          .read(activeConversationProvider.notifier)
          .set(currentConversation.copyWith(title: 'Refreshed current chat'));
      messagesGate.complete();
      await opening;
      await tester.pumpAndSettle();

      check(container.read(hermesActiveSessionProvider)).equals('session-1');
      check(container.read(activeConversationProvider)?.id)
          .equals('local:hermes_session-1');
    },
  );

  testWidgets('clearing an empty selection cancels an in-flight session open', (
    tester,
  ) async {
    final messagesGate = Completer<void>();
    final service = _FakeHermesApiService(messagesGate: messagesGate);
    final container = ProviderContainer(
      retry: (retryCount, error) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(service),
        modelsProvider.overrideWith(_FailingModels.new),
      ],
    );
    addTearDown(container.dispose);

    late BuildContext actionContext;
    late WidgetRef widgetRef;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) => Consumer(
            builder: (context, ref, child) {
              actionContext = context;
              widgetRef = ref;
              return const Scaffold(body: SizedBox.shrink());
            },
          ),
        ),
        GoRoute(
          path: Routes.chat,
          builder: (context, state) => const Scaffold(body: SizedBox.shrink()),
        ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    check(container.read(activeConversationProvider)).isNull();

    final opening = openHermesSession(
      actionContext,
      widgetRef,
      const HermesSessionSummary(id: 'session-1', title: 'Saved session'),
    );
    await service.messagesStarted.future;

    // Starting a new chat or selecting another destination must supersede
    // the pending open even before that open has populated active state.
    container.read(activeConversationProvider.notifier).clear();
    messagesGate.complete();
    await opening;
    await tester.pumpAndSettle();

    check(container.read(hermesActiveSessionProvider)).isNull();
    check(container.read(activeConversationProvider)).isNull();
  });

  final modelScenarios = <String, Models Function()>{
    'model loading fails': _FailingModels.new,
    'the model list has no Hermes entry': () =>
        _TestModels(const [Model(id: 'owui-model', name: 'OpenWebUI model')]),
  };

  for (final scenario in modelScenarios.entries) {
    testWidgets('opening a session binds a safe synthetic Hermes model when '
        '${scenario.key}', (tester) async {
      final service = _FakeHermesApiService();
      final previousModel = const Model(
        id: 'owui-model',
        name: 'OpenWebUI model',
      );
      final container = ProviderContainer(
        retry: (retryCount, error) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
          hermesApiServiceProvider.overrideWithValue(service),
          modelsProvider.overrideWith(scenario.value),
          selectedModelProvider.overrideWith(
            () => _SeededSelectedModel(previousModel),
          ),
        ],
      );
      addTearDown(container.dispose);

      late BuildContext actionContext;
      late WidgetRef widgetRef;
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => Consumer(
              builder: (context, ref, child) {
                actionContext = context;
                widgetRef = ref;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
          GoRoute(
            path: Routes.chat,
            builder: (context, state) =>
                const Scaffold(body: SizedBox.shrink()),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      await openHermesSession(
        actionContext,
        widgetRef,
        const HermesSessionSummary(id: 'session-1', title: 'Saved session'),
      );
      await tester.pumpAndSettle();

      final selectedModel = container.read(selectedModelProvider);
      check(selectedModel).isNotNull();
      check(isHermesModel(selectedModel!)).isTrue();
      check(selectedModel.id).equals(kHermesDefaultModelId);
      check(container.read(isManualModelSelectionProvider)).isTrue();
      check(container.read(hermesActiveSessionProvider)).equals('session-1');

      final activeConversation = container.read(activeConversationProvider);
      check(activeConversation).isNotNull();
      check(activeConversation!.id).equals('local:hermes_session-1');
      check(activeConversation.model).equals(kHermesDefaultModelId);
      check(activeConversation.messages.single.model)
          .equals(kHermesDefaultModelId);
    });
  }

  group('open failures', () {
    final l10n = AppLocalizationsEn();
    final failureScenarios = <String, (Object, String)>{
      'an oversized transcript': (
        const HermesResponseTooLargeException(),
        l10n.hermesSessionTooLarge,
      ),
      'a session.resume not-found reply': (
        const HermesDesktopRpcException('Session not found', code: 4007),
        l10n.hermesSessionNotFound,
      ),
      'a REST 404': (
        DioException(
          requestOptions: RequestOptions(path: '/api/sessions/x/messages'),
          response: Response(
            requestOptions: RequestOptions(path: '/api/sessions/x/messages'),
            statusCode: 404,
          ),
        ),
        l10n.hermesSessionNotFound,
      ),
      'another gateway RPC error': (
        const HermesDesktopRpcException(
          'Session too large to resume',
          code: 4130,
        ),
        l10n.hermesSessionLoadFailedDetail(
          'Session too large to resume (4130)',
        ),
      ),
      'an unrelated failure': (
        StateError('socket closed'),
        l10n.hermesSessionLoadFailed,
      ),
    };

    for (final scenario in failureScenarios.entries) {
      testWidgets('${scenario.key} shows a specific message and does not '
          'open the chat', (tester) async {
        final (error, expectedMessage) = scenario.value;
        final service = _FakeHermesApiService(messagesError: error);
        final container = ProviderContainer(
          retry: (retryCount, error) => null,
          overrides: [hermesApiServiceProvider.overrideWithValue(service)],
        );
        addTearDown(container.dispose);

        late BuildContext actionContext;
        late WidgetRef widgetRef;
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => Consumer(
                builder: (context, ref, child) {
                  actionContext = context;
                  widgetRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
            GoRoute(
              path: Routes.chat,
              builder: (context, state) =>
                  const Scaffold(body: SizedBox.shrink()),
            ),
          ],
        );
        addTearDown(router.dispose);
        attachRouterForTest(router);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await openHermesSession(
          actionContext,
          widgetRef,
          const HermesSessionSummary(id: 'session-1', title: 'Saved session'),
        );
        await tester.pump();

        check(find.text(expectedMessage).evaluate()).length.equals(1);
        check(container.read(hermesActiveSessionProvider)).isNull();
        check(container.read(activeConversationProvider)).isNull();
        check(router.state.uri.path).equals('/');
        await tester.pumpAndSettle();
      });
    }

    testWidgets('a session the native drawer names by id says whether it '
        'opened, failed or was overtaken', (tester) async {
      Future<(BuildContext, WidgetRef, ProviderContainer)> pump(
        _FakeHermesApiService service,
      ) async {
        final container = ProviderContainer(
          retry: (retryCount, error) => null,
          overrides: [
            secureStorageProvider.overrideWithValue(
              FlutterSecureKeyValueStore(),
            ),
            hermesApiServiceProvider.overrideWithValue(service),
            modelsProvider.overrideWith(_FailingModels.new),
            authStateManagerProvider.overrideWith(
              _SignedOutAuthStateManager.new,
            ),
            reviewerModeProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);
        late BuildContext actionContext;
        late WidgetRef widgetRef;
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => Consumer(
                builder: (context, ref, child) {
                  actionContext = context;
                  widgetRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
            GoRoute(
              path: Routes.chat,
              builder: (context, state) =>
                  const Scaffold(body: SizedBox.shrink()),
            ),
          ],
        );
        addTearDown(router.dispose);
        attachRouterForTest(router);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        await tester.pumpAndSettle();
        return (actionContext, widgetRef, container);
      }

      var (context, ref, container) = await pump(_FakeHermesApiService());
      check(
        await openHermesSessionById(context, ref, 'session-1'),
      ).equals(HermesSessionOpenOutcome.opened);
      check(
        container.read(activeConversationProvider)?.id,
      ).equals('local:hermes_session-1');
      await tester.pumpAndSettle();

      // Deleted, and there again as something else wrote to it: what is
      // written in it is kept.
      await pumpDatabaseOperation(tester, () => deleteHermesSessionLeavingIt(container, 'session-1'));
      const back = HermesSessionSummary(id: 'session-1', title: 'Tide tables');
      await openHermesSessionReading(tester.element(find.byType(Scaffold)), container.read, back, invalidate: container.invalidate);
      final drafts = container.read(directLocalDatabaseProvider).composerDraftsDao;
      final scope = 'hermes:${container.read(activeConversationProvider)!.metadata[kHermesConnectionIdentityMetadataKey]}';
      await pumpDatabaseOperation(tester, () => drafts.saveDraft(scope: scope, chatId: 'local:hermes_session-1', content: 'Half', updatedAt: 1));
      await tester.pumpAndSettle();

      (context, ref, container) = await pump(
        _FakeHermesApiService(messagesError: StateError('socket closed')),
      );
      check(
        await openHermesSessionById(context, ref, 'session-1'),
      ).equals(HermesSessionOpenOutcome.failed);
      await tester.pumpAndSettle();

      final gate = Completer<void>();
      final held = _FakeHermesApiService(messagesGate: gate);
      (context, ref, container) = await pump(held);
      final first = openHermesSessionById(context, ref, 'session-1');
      await held.messagesStarted.future;
      final second = openHermesSessionById(context, ref, 'session-2');
      gate.complete();
      check(await first).equals(HermesSessionOpenOutcome.overtaken);
      check(await second).equals(HermesSessionOpenOutcome.opened);
      await tester.pumpAndSettle();

      // The person went somewhere else while the session was read: it does
      // not open over that.
      final waiting = Completer<void>();
      final slow = _FakeHermesApiService(messagesGate: waiting);
      (context, ref, container) = await pump(slow);
      var wanted = true;
      final late = openHermesSessionById(
        context,
        ref,
        'session-1',
        stillWanted: () => wanted,
      );
      await slow.messagesStarted.future;
      wanted = false;
      waiting.complete();
      check(await late).equals(HermesSessionOpenOutcome.overtaken);
      check(container.read(activeConversationProvider)).isNull();
      check(container.read(hermesActiveSessionProvider)).isNull();
      await tester.pumpAndSettle();

      // The chat showing, opened again and overtaken by a newer pick before
      // it commits: overtaken, though the chat showing is still that one.
      final again = _FakeHermesApiService();
      (context, ref, container) = await pump(again);
      check(
        await openHermesSessionById(context, ref, 'session-1'),
      ).equals(HermesSessionOpenOutcome.opened);
      final reread = Completer<void>();
      again.nextMessagesGate = reread;
      final reopened = openHermesSessionById(context, ref, 'session-1');
      container.read(hermesSessionNavigationEpochProvider.notifier).beginOpen();
      reread.complete();
      check(await reopened).equals(HermesSessionOpenOutcome.overtaken);
      await tester.pumpAndSettle();
    });

    test('server-provided detail is bounded and stripped of control text', () {
      final message = hermesSessionLoadFailureMessage(
        l10n,
        HermesDesktopRpcException(
          'line one\nline\u0000two ${'x' * 300}',
          code: 5000,
        ),
      );

      check(message).startsWith('Could not load this conversation: ');
      check(message).not((it) => it.contains('\n'));
      check(message).not((it) => it.contains('\u0000'));
      check(message).contains('line one line two');
      check(message).endsWith('\u2026 (5000)');
      check(message.length).isLessThan(200);
    });

    test('timed-out or disconnected RPC replies stay generic', () {
      check(
        hermesSessionLoadFailureMessage(
          l10n,
          const HermesDesktopRpcException('timed out', timedOut: true),
        ),
      ).equals(l10n.hermesSessionLoadFailed);
    });

    test('canonical refusal detail and not_found map cleanly', () {
      check(
        hermesSessionLoadFailureMessage(
          l10n,
          const HermesDesktopRpcException(
            'runtime_draining',
            code: 4001,
            data: {
              'reason': 'runtime_draining',
              'detail': 'the profile is still starting',
            },
          ),
        ),
      ).equals(
        l10n.hermesSessionLoadFailedDetail(
          'the profile is still starting (4001)',
        ),
      );
      check(
        hermesSessionLoadFailureMessage(
          l10n,
          const HermesDesktopRpcException(
            'profile_mismatch',
            code: 4001,
            data: {'reason': 'profile_mismatch'},
          ),
        ),
      ).equals(l10n.hermesSessionLoadFailedDetail('profile_mismatch (4001)'));
      check(
        hermesSessionLoadFailureMessage(
          l10n,
          const HermesDesktopRpcException(
            'not_found',
            code: 4001,
            data: {'reason': 'not_found'},
          ),
        ),
      ).equals(l10n.hermesSessionNotFound);
    });
  });

  testWidgets('opening a session restores locally trusted document prompts', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    addTearDown(PreferencesStore.debugReset);
    const document = HermesPreparedDocument(
      id: 'hdoc_222222222222222222222222',
      name: 'notes.txt',
      mimeType: 'text/plain',
      size: 5,
      extractedText: 'Notes',
      truncated: false,
    );
    final prompt = 'Summarize.\n\n${document.renderForPrompt()}';
    final service = _FakeHermesApiService(
      messages: [
        {'id': 'user-1', 'role': 'user', 'content': prompt},
      ],
    );
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(service),
        modelsProvider.overrideWith(_FailingModels.new),
        authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final principalId = container
        .read(hermesConfigProvider.notifier)
        .documentTrustPrincipalId();
    await HermesLocalDocumentTrustStore.remember(
      connectionIdentity: HermesLocalDocumentTrustStore.connectionIdentity(
        endpointIdentity: 'https://hermes.example:443',
        principalId: principalId,
      ),
      sessionId: 'session-with-document',
      messageId: 'user-1',
      promptText: prompt,
      documentEnvelopes: [document.renderForPrompt()],
    );

    late BuildContext actionContext;
    late WidgetRef widgetRef;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) => Consumer(
            builder: (context, ref, child) {
              actionContext = context;
              widgetRef = ref;
              return const Scaffold(body: SizedBox.shrink());
            },
          ),
        ),
        GoRoute(
          path: Routes.chat,
          builder: (context, state) => const Scaffold(body: SizedBox.shrink()),
        ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    await openHermesSession(
      actionContext,
      widgetRef,
      const HermesSessionSummary(
        id: 'session-with-document',
        title: 'Saved session',
      ),
    );
    await tester.pumpAndSettle();

    final message = container.read(activeConversationProvider)!.messages.single;
    check(message.content).equals('Summarize.');
    check(message.files!.single['id']).equals(document.id);
  });

  testWidgets(
    'HermesBotTile highlights canonical_session selection and surfaces RPC '
    'refusal detail; the drawer, naming the bot, opens it as its row does, '
    'and a bot not on the roster does not open',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final bot = HermesBot.fromJson({
        'name': 'researcher',
        'ui_meta': {
          'hermes-bots': {'title': 'Research'},
        },
        'canonical_session': {
          'id': 'bot-root-1',
          'resolved_id': 'bot-tip-1',
          'preview': 'Canonical summary',
          'last_active': 1767226000,
        },
      })!;
      final service = _scriptedBotDesktopService(
        resumeError: const {
          'code': 4001,
          'message': 'profile_mismatch',
          'data': {'reason': 'profile_mismatch'},
        },
      );
      addTearDown(service.close);
      final container = ProviderContainer(
        retry: (retryCount, error) => null,
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          hermesBotsProvider.overrideWith((ref) async => [bot]),
        ],
      );
      addTearDown(container.dispose);
      container.read(hermesActiveSessionProvider.notifier).set('bot-root-1');
      late BuildContext actionContext;
      late WidgetRef widgetRef;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, child) {
                  actionContext = context;
                  widgetRef = ref;
                  return HermesBotTile(bot: bot);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      check(
        find.byKey(const ValueKey<String>('conversation-tile-active-tint'))
            .evaluate(),
      ).length.equals(1);

      container.read(hermesActiveSessionProvider.notifier).set('bot-tip-1');
      await tester.pumpAndSettle();
      check(
        find.byKey(const ValueKey<String>('conversation-tile-active-tint'))
            .evaluate(),
      ).length.equals(1);

      final refusal = find.text(
        l10n.hermesSessionLoadFailedDetail('profile_mismatch (4001)'),
      );
      await tester.tap(find.byType(HermesBotTile));
      await tester.pumpAndSettle();
      check(refusal.evaluate()).length.equals(1);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      check(refusal.evaluate()).isEmpty();

      check(await openHermesBot(actionContext, widgetRef, 'nobody')).isNull();
      final refused = openHermesBot(actionContext, widgetRef, 'researcher');
      await tester.pumpAndSettle();
      check(await refused).equals(HermesSessionOpenOutcome.failed);
      check(refusal.evaluate()).length.equals(1);
    },
  );

  testWidgets('a Bot Chat that breaks while it opens says so, as the bot '
      'row did', (tester) async {
    final l10n = AppLocalizationsEn();
    final bot = HermesBot.fromJson({
      'name': 'researcher',
      'ui_meta': {
        'hermes-bots': {'title': 'Research'},
      },
    })!;
    final service = _scriptedBotDesktopService();
    addTearDown(service.close);
    final container = ProviderContainer(
      retry: (retryCount, error) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        hermesApiServiceProvider.overrideWithValue(service),
        hermesConfigProvider.overrideWith(
          () => _BreaksInsideTheOpen(service.config),
        ),
        modelsProvider.overrideWith(_FailingModels.new),
        authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    late BuildContext actionContext;
    late WidgetRef widgetRef;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, child) {
                actionContext = context;
                widgetRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final opened = openHermesBotChat(actionContext, widgetRef, bot);
    await tester.pumpAndSettle();

    check(await opened).equals(HermesSessionOpenOutcome.failed);
    check(
      find.text(l10n.hermesSessionLoadFailed).evaluate(),
    ).length.equals(1);
  });

  group('the latest Hermes pick wins', () {
    const bot = HermesBot(
      name: 'researcher',
      title: 'Research',
      chatSessionId: 'bot-root-1',
      hasAvatar: true,
    );
    late Completer<String?> picture;
    late Completer<List<HermesBot>> roster;
    late ProviderContainer container;
    late BuildContext actionContext;
    late WidgetRef widgetRef;
    late List<HermesDesktopApiService> inUse;

    /// A gateway whose bot's picture and roster are read when the test
    /// says, and an app that can open what they resolve. A gateway that
    /// [refuses] turns the Bot Chat away; with [admitsNoOpen] a connection
    /// edit is under way.
    Future<void> pump(
      WidgetTester tester, {
      bool refuses = false,
      bool admitsNoOpen = false,
      Future<void>? resumeGate,
    }) async {
      picture = Completer<String?>();
      roster = Completer<List<HermesBot>>();
      final service = _scriptedBotDesktopService(
        resumeGate: resumeGate,
        resumeError: refuses
            ? const {
                'code': 4001,
                'message': 'profile_mismatch',
                'data': {'reason': 'profile_mismatch'},
              }
            : null,
      );
      addTearDown(service.close);
      inUse = [service];
      container = ProviderContainer(
        retry: (retryCount, error) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(
            FlutterSecureKeyValueStore(),
          ),
          hermesApiServiceProvider.overrideWith((ref) => inUse.single),
          if (admitsNoOpen)
            hermesConfigProvider.overrideWith(
              () => _AdmitsNoOpen(service.config),
            ),
          hermesBotAvatarProvider.overrideWith((ref, name) => picture.future),
          hermesBotsProvider.overrideWith((ref) => roster.future),
          modelsProvider.overrideWith(_FailingModels.new),
          authStateManagerProvider.overrideWith(
            _SignedOutAuthStateManager.new,
          ),
          reviewerModeProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            // Under the app's localizations, as a sidebar row is.
            builder: (context, state) => Consumer(
              builder: (context, ref, child) {
                actionContext = context;
                widgetRef = ref;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
          GoRoute(
            path: Routes.chat,
            builder: (context, state) =>
                const Scaffold(body: SizedBox.shrink()),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    /// Another session's open beginning, as `openHermesSessionReading`
    /// begins one.
    ({int epoch, CancelToken cancelToken}) sessionOpenBegins() =>
        container.read(hermesSessionNavigationEpochProvider.notifier).beginOpen();

    /// A session row's open loading: begun and marked as opening, as
    /// `openHermesSessionReading` does.
    ({int epoch, CancelToken cancelToken}) sessionRowLoads(String id) {
      final open = sessionOpenBegins();
      container.read(hermesOpeningSessionIdProvider.notifier).set(id);
      return open;
    }

    /// The session row's read ending, cancelled, as its `finally` ends it.
    void sessionRowEnds(({int epoch, CancelToken cancelToken}) open) {
      final navigation = container.read(
        hermesSessionNavigationEpochProvider.notifier,
      );
      navigation.finishOpen(open.cancelToken);
      if (!navigation.openInFlight) {
        container.read(hermesOpeningSessionIdProvider.notifier).set(null);
      }
    }

    String? spinning() => container.read(hermesOpeningSessionIdProvider);

    testWidgets('a session row loading, then a bot whose chat is refused: '
        'the row stops spinning', (tester) async {
      await pump(tester, refuses: true);
      final row = sessionRowLoads('older-1');
      final opening = openHermesBotChat(actionContext, widgetRef, bot);
      // The bot's claim owns the mark: the row it cancelled stops at once,
      // and stays stopped as its read ends while the bot resolves.
      check(spinning()).isNull();
      sessionRowEnds(row);
      check(spinning()).isNull();
      await tester.pumpAndSettle();

      check(await opening).equals(HermesSessionOpenOutcome.failed);
      check(spinning()).isNull();
    });

    testWidgets('a session row loading, then a bot whose open is not '
        'admitted: the row stops spinning', (tester) async {
      await pump(tester, admitsNoOpen: true);
      picture.complete(null);
      final row = sessionRowLoads('older-1');
      final opening = openHermesBotChat(actionContext, widgetRef, bot);
      sessionRowEnds(row);
      await tester.pumpAndSettle();

      check(await opening).equals(HermesSessionOpenOutcome.failed);
      check(spinning()).isNull();
    });

    testWidgets('a bot whose chat is refused after a newer pick, or once it '
        'is no longer wanted, gives way without saying so', (tester) async {
      await pump(tester, refuses: true);
      final refusal = find.text(
        AppLocalizationsEn().hermesSessionLoadFailedDetail(
          'profile_mismatch (4001)',
        ),
      );
      final picked = openHermesBotChat(actionContext, widgetRef, bot);
      sessionOpenBegins();
      await tester.pumpAndSettle();
      check(await picked).equals(HermesSessionOpenOutcome.overtaken);
      check(refusal.evaluate()).isEmpty();

      final left = openHermesBotChat(
        actionContext,
        widgetRef,
        bot,
        stillWanted: () => false,
      );
      await tester.pumpAndSettle();
      check(await left).equals(HermesSessionOpenOutcome.overtaken);
      check(refusal.evaluate()).isEmpty();
    });

    testWidgets('a bot refused once another connection came into use gives '
        'way without saying so', (tester) async {
      final resumed = Completer<void>();
      await pump(tester, refuses: true, resumeGate: resumed.future);
      final opening = openHermesBotChat(actionContext, widgetRef, bot);
      await tester.pump();
      final other = _scriptedBotDesktopService();
      addTearDown(other.close);
      inUse[0] = other;
      container.invalidate(hermesApiServiceProvider);
      resumed.complete();
      await tester.pumpAndSettle();

      check(await opening).equals(HermesSessionOpenOutcome.overtaken);
      check(
        find.text(
          AppLocalizationsEn().hermesSessionLoadFailedDetail(
            'profile_mismatch (4001)',
          ),
        ).evaluate(),
      ).isEmpty();
    });

    testWidgets('named by the drawer, a lookup the person has left gives '
        'way when the roster read fails or has no such bot', (tester) async {
      await pump(tester);
      final failed = openHermesBot(actionContext, widgetRef, 'researcher');
      sessionOpenBegins();
      roster.completeError(StateError('gateway went away'));
      await tester.pumpAndSettle();
      check(await failed).equals(HermesSessionOpenOutcome.overtaken);

      roster = Completer<List<HermesBot>>()..complete([bot]);
      final missing = openHermesBot(
        actionContext,
        widgetRef,
        'nobody',
        stillWanted: () => false,
      );
      await tester.pumpAndSettle();
      check(container.read(hermesBotsProvider).value!.single).equals(bot);
      check(await missing).equals(HermesSessionOpenOutcome.overtaken);
    });

    testWidgets('a session row loading, then the drawer names a bot the '
        'roster does not have, or one on a connection that went: the row '
        'stops spinning', (tester) async {
      await pump(tester);
      picture.complete(null);
      var row = sessionRowLoads('older-1');
      final missing = openHermesBot(actionContext, widgetRef, 'nobody');
      check(spinning()).isNull();
      sessionRowEnds(row);
      roster.complete([bot]);
      await tester.pumpAndSettle();
      check(await missing).isNull();
      check(spinning()).isNull();

      // The roster is held again; another connection comes in meanwhile.
      roster = Completer<List<HermesBot>>();
      container.invalidate(hermesBotsProvider);
      row = sessionRowLoads('older-2');
      final moved = openHermesBot(actionContext, widgetRef, 'researcher');
      sessionRowEnds(row);
      final other = _scriptedBotDesktopService();
      addTearDown(other.close);
      inUse[0] = other;
      container.invalidate(hermesApiServiceProvider);
      roster.complete([bot]);
      await tester.pumpAndSettle();
      check(await moved).equals(HermesSessionOpenOutcome.overtaken);
      check(spinning()).isNull();
    });

    testWidgets('a bot tapped, then a session: the bot gives way', (
      tester,
    ) async {
      await pump(tester);
      final opening = openHermesBotChat(actionContext, widgetRef, bot);
      await tester.pump();
      final session = sessionOpenBegins();
      picture.complete(null);
      await tester.pumpAndSettle();

      check(await opening).equals(HermesSessionOpenOutcome.overtaken);
      check(container.read(activeConversationProvider)).isNull();
      check(session.cancelToken.isCancelled).isFalse();
    });

    testWidgets('a session loading, then a bot tapped: the session\'s read '
        'is cancelled and the bot opens', (tester) async {
      await pump(tester);
      final older = sessionOpenBegins();
      final opening = openHermesBotChat(actionContext, widgetRef, bot);
      await tester.pump();
      check(older.cancelToken.isCancelled).isTrue();
      picture.complete(null);
      await tester.pumpAndSettle();

      check(await opening).equals(HermesSessionOpenOutcome.opened);
      check(
        container.read(activeConversationProvider)?.id,
      ).equals('local:hermes_bot-root-1');
    });

    testWidgets('named by the drawer, as the drawer asks it (still wanted '
        'while Flutter shows the same), the bot is the latest pick across '
        'the roster read', (tester) async {
      await pump(tester);
      picture.complete(null);
      final shownAsked = container.read(activeConversationProvider)?.id;
      bool stillWanted() =>
          container.read(activeConversationProvider)?.id == shownAsked;

      // A session loading, then the bot named: the bot opens.
      final older = sessionOpenBegins();
      final byName = openHermesBot(
        actionContext,
        widgetRef,
        'researcher',
        stillWanted: stillWanted,
      );
      await tester.pump();
      check(older.cancelToken.isCancelled).isTrue();
      roster.complete([bot]);
      await tester.pumpAndSettle();
      check(await byName).equals(HermesSessionOpenOutcome.opened);
      check(
        container.read(activeConversationProvider)?.id,
      ).equals('local:hermes_bot-root-1');
    });

    testWidgets('named by the drawer, then a session picked during the '
        'roster read: the bot gives way', (tester) async {
      await pump(tester);
      picture.complete(null);
      final byName = openHermesBot(actionContext, widgetRef, 'researcher');
      await tester.pump();
      sessionOpenBegins();
      roster.complete([bot]);
      await tester.pumpAndSettle();
      check(await byName).equals(HermesSessionOpenOutcome.overtaken);
      check(container.read(activeConversationProvider)).isNull();
    });
  });

  testWidgets('a bot named by the drawer is looked up on the roster of the '
      'connection in use, not the one before it', (tester) async {
    const bot = HermesBot(name: 'researcher', title: 'Research');
    final first = _scriptedBotDesktopService();
    addTearDown(first.close);
    final second = _scriptedBotDesktopService();
    addTearDown(second.close);
    final inUse = [first];
    final container = ProviderContainer(
      retry: (retryCount, error) => null,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => inUse.single),
        hermesBotsProvider.overrideWith((ref) async {
          // The first connection has the bot; the second has none.
          return identical(ref.watch(hermesApiServiceProvider), first)
              ? [bot]
              : const <HermesBot>[];
        }),
      ],
    );
    addTearDown(container.dispose);
    late BuildContext actionContext;
    late WidgetRef widgetRef;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, child) {
                actionContext = context;
                widgetRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The first connection's roster is held, then the second comes in.
    await container.read(hermesBotsProvider.future);
    inUse[0] = second;
    container.invalidate(hermesApiServiceProvider);

    final byName = openHermesBot(actionContext, widgetRef, 'researcher');
    await tester.pumpAndSettle();
    check(await byName).isNull();
  });

  testWidgets(
    'HermesSessionTile opens on the latest tail page, shows loading state, and cancels on switch',
    (tester) async {
      final firstPageGate = Completer<void>();
      final firstPageRequested = Completer<void>();
      var firstCancelled = false;
      final requestedQueries = <Map<String, String>>[];

      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
        ),
        dio: Dio()
          ..httpClientAdapter = _ScriptedTileAdapter((options, cancelFuture) async {
            if (options.path.endsWith('/api/status')) {
              return ResponseBody.fromString(
                jsonEncode({'auth_required': false, 'gateway_running': true}),
                200,
                headers: {
                  Headers.contentTypeHeader: [Headers.jsonContentType],
                },
              );
            }
            if (options.path.contains('/messages')) {
              requestedQueries.add(
                Map<String, String>.from(options.uri.queryParameters),
              );
              if (options.path.contains('/sess-slow/messages')) {
                if (!firstPageRequested.isCompleted) {
                  firstPageRequested.complete();
                }
                unawaited(
                  cancelFuture?.then((_) {
                    firstCancelled = true;
                    if (!firstPageGate.isCompleted) {
                      firstPageGate.complete();
                    }
                  }),
                );
                await firstPageGate.future;
              }
              final limit = int.parse(
                options.uri.queryParameters['limit'] ?? '50',
              );
              final rows = [
                for (var i = 1; i <= limit; i++)
                  {
                    'id': 100 + i,
                    'role': i.isOdd ? 'user' : 'assistant',
                    'content': 'Tail $i',
                  },
              ];
              return ResponseBody.fromString(
                jsonEncode({
                  'session_id': 'sess-fast',
                  'messages': rows,
                  'pagination': {
                    'limit': limit,
                    'offset': 0,
                    'order': 'latest',
                    'returned': rows.length,
                  },
                }),
                200,
                headers: {
                  Headers.contentTypeHeader: [Headers.jsonContentType],
                },
              );
            }
            return ResponseBody.fromString('{}', 404);
          }),
        rpc: HermesDesktopRpcClient(
          channelFactory: (_, _, {httpClient}) {
            final incoming = StreamController<dynamic>.broadcast();
            final channel = _TileWsChannel();
            final sink = _TileWsSink();
            when(() => channel.ready).thenAnswer((_) async {});
            when(() => channel.stream).thenAnswer((_) {
              scheduleMicrotask(() {
                if (!incoming.isClosed) {
                  incoming.add(
                    jsonEncode({
                      'jsonrpc': '2.0',
                      'method': 'event',
                      'params': {
                        'type': 'gateway.ready',
                        'payload': {
                          'session_authority': true,
                          'heartbeat': false,
                        },
                      },
                    }),
                  );
                }
              });
              return incoming.stream;
            });
            when(() => channel.sink).thenReturn(sink);
            when(() => sink.close(any(), any())).thenAnswer((_) => incoming.close());
            when(() => sink.add(any())).thenAnswer((invocation) {
              final raw = invocation.positionalArguments.single as String;
              final frame = jsonDecode(raw) as Map<String, dynamic>;
              final id = frame['id'];
              final method = frame['method'];
              if (id == null) return;
              if (method == 'session.resume') {
                final params = frame['params'] as Map<String, dynamic>;
                final sid = params['session_id']?.toString() ?? 'sess-fast';
                scheduleMicrotask(
                  () => incoming.add(
                    jsonEncode({
                      'jsonrpc': '2.0',
                      'id': id,
                      'result': {
                        'session_id': sid,
                        'stored_session_id': sid,
                        'running': false,
                        'messages': const <Object?>[],
                        'info': {'desktop_protocol': 2},
                      },
                    }),
                  ),
                );
                return;
              }
              scheduleMicrotask(
                () => incoming.add(
                  jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': const {}}),
                ),
              );
            });
            return channel;
          },
        ),
      );
      addTearDown(service.close);

      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => Scaffold(
              body: Column(
                children: const [
                  HermesSessionTile(
                    session: HermesSessionSummary(
                      id: 'sess-slow',
                      title: 'Long Slow Session',
                    ),
                  ),
                  HermesSessionTile(
                    session: HermesSessionSummary(
                      id: 'sess-fast',
                      title: 'Fast Tail Session',
                    ),
                  ),
                ],
              ),
            ),
          ),
          GoRoute(
            path: Routes.chat,
            builder: (context, state) => const Scaffold(body: Text('ChatView')),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);

      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
          authStateManagerProvider.overrideWith(_SignedOutAuthStateManager.new),
          hermesConfigProvider.overrideWith(
            () => _FixedHermesConfigController(service.config),
          ),
          hermesApiServiceProvider.overrideWithValue(service),
          modelsProvider.overrideWith(
            () => _TestModels([hermesSyntheticModel(name: 'Hermes')]),
          ),
          selectedModelProvider.overrideWith(
            () => _SeededSelectedModel(hermesSyntheticModel(name: 'Hermes')),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap the slow session: loading state appears on its tile while pending.
      await tester.tap(find.text('Long Slow Session'));
      await tester.pump();
      for (var i = 0; i < 20 && !firstPageRequested.isCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      check(firstPageRequested.isCompleted).isTrue();
      await tester.pump();
      check(container.read(hermesOpeningSessionIdProvider)).equals('sess-slow');

      // Tap the fast session before the slow one finishes: cancels the first
      // request's CancelToken and opens immediately on the single tail page.
      await tester.tap(find.text('Fast Tail Session'));
      await tester.pumpAndSettle();
      if (!firstPageGate.isCompleted) firstPageGate.complete();
      for (var i = 0;
          i < 20 && container.read(hermesOpeningSessionIdProvider) != null;
          i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      check(firstCancelled).isTrue();
      check(container.read(hermesOpeningSessionIdProvider)).isNull();
      check(container.read(hermesActiveSessionProvider)).equals('sess-fast');
      final paging = container.read(hermesTranscriptPagingProvider);
      check(paging).isNotNull();
      check(paging!.sessionId).equals('sess-fast');
      check(paging.hasOlder).isTrue();
      check(paging.nextOffset).equals(50);
      check(requestedQueries.last['order']).equals('latest');
      check(requestedQueries.last['limit']).equals('50');
      check(find.text('ChatView').evaluate()).length.equals(1);
    },
  );
}

final class _ScriptedTileAdapter implements HttpClientAdapter {
  _ScriptedTileAdapter(this._handler);

  final Future<ResponseBody> Function(
    RequestOptions options,
    Future<void>? cancelFuture,
  ) _handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => _handler(options, cancelFuture);
}

final class _TileWsChannel extends Mock implements WebSocketChannel {}

final class _TileWsSink extends Mock implements WebSocketSink {}

final class _TileStatusAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'auth_required': false, 'gateway_running': true}),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

HermesDesktopApiService _scriptedBotDesktopService({
  Map<String, Object?>? resumeError,
  Future<void>? resumeGate,
}) => HermesDesktopApiService(
  config: HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
  ),
  dio: Dio()..httpClientAdapter = _TileStatusAdapter(),
  rpc: HermesDesktopRpcClient(
    channelFactory: (_, _, {httpClient}) {
      final incoming = StreamController<dynamic>.broadcast();
      final channel = _TileWsChannel();
      final sink = _TileWsSink();
      when(() => channel.ready).thenAnswer((_) async {});
      when(() => channel.stream).thenAnswer((_) {
        scheduleMicrotask(() {
          if (!incoming.isClosed) {
            incoming.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'method': 'event',
                'params': {
                  'type': 'gateway.ready',
                  'payload': {'session_authority': true},
                },
              }),
            );
          }
        });
        return incoming.stream;
      });
      when(() => channel.sink).thenReturn(sink);
      when(() => sink.close(any(), any())).thenAnswer((_) => incoming.close());
      when(() => sink.add(any())).thenAnswer((invocation) {
        final raw = invocation.positionalArguments.single as String;
        final frame = jsonDecode(raw) as Map<String, dynamic>;
        final id = frame['id'];
        final method = frame['method'];
        if (id == null) return;
        if (method == 'session.resume') {
          final params = frame['params'] as Map<String, dynamic>;
          final sid = params['session_id']?.toString() ?? 'bot-chat-1';
          void reply() => incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              if (resumeError != null)
                'error': resumeError
              else
                'result': {
                  'session_id': sid,
                  'stored_session_id': sid,
                  'running': false,
                  'messages': const <Object?>[],
                  'info': {'desktop_protocol': 2},
                },
            }),
          );
          if (resumeGate != null) {
            unawaited(resumeGate.then((_) => reply()));
          } else {
            scheduleMicrotask(reply);
          }
          return;
        }
        scheduleMicrotask(
          () => incoming.add(
            jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': const {}}),
          ),
        );
      });
      return channel;
    },
  ),
);

class _FakeHermesApiService extends HermesApiService {
  _FakeHermesApiService({
    this.messages = const <Map<String, dynamic>>[
      <String, dynamic>{'role': 'assistant', 'content': 'Saved response'},
    ],
    this.deleteGate,
    this.messagesGate,
    this.messagesError,
  }) : super(
         config: const HermesConfig(
           enabled: true,
           baseUrl: 'https://hermes.example',
           apiKey: 'test-key',
         ),
       );

  final List<Map<String, dynamic>> messages;
  final Completer<void>? deleteGate;
  final Completer<void>? messagesGate;
  final Object? messagesError;
  final deleteStarted = Completer<void>();
  final messagesStarted = Completer<void>();
  final List<String> deletedSessionIds = [];
  final List<String> forkedSessionIds = [];
  final List<String> operationLog = [];

  @override
  Future<String> forkSession(String id) async {
    forkedSessionIds.add(id);
    return '$id-copy';
  }

  final List<String?> createdSessionTitles = [];

  /// When set, the next session created waits for it.
  Completer<void>? createGate;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async {
    createdSessionTitles.add(title);
    final gate = createGate;
    createGate = null;
    await gate?.future;
    return 'harbor-notes-copy';
  }

  int sessionListCalls = 0;
  List<Map<String, dynamic>> sessionList = const [];
  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async {
    sessionListCalls++;
    return sessionList;
  }

  /// Messages of particular sessions; others return [messages].
  final Map<String, List<Map<String, dynamic>>> messagesById = {};

  /// When set, the next read waits for it.
  Completer<void>? nextMessagesGate;

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    operationLog.add('get:$id');
    if (!messagesStarted.isCompleted) messagesStarted.complete();
    final once = nextMessagesGate;
    nextMessagesGate = null;
    await once?.future;
    await messagesGate?.future;
    if (messagesError != null) throw messagesError!;
    return messagesById[id] ?? messages;
  }

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {
    deletedSessionIds.add(id);
    operationLog.add('delete-start:$id');
    if (!deleteStarted.isCompleted) deleteStarted.complete();
    await deleteGate?.future;
    operationLog.add('delete-complete:$id');
  }
}

class _SeededActiveConversation extends ActiveConversationNotifier {
  _SeededActiveConversation(this.initialConversation);

  final Conversation initialConversation;

  @override
  Conversation? build() => initialConversation;
}

class _FixedHermesConfigController extends HermesConfigController {
  _FixedHermesConfigController(this.initialConfig);

  final HermesConfig initialConfig;

  @override
  HermesConfig build() => initialConfig;
}

/// Breaks once a Bot Chat has resolved and its open has begun, as a
/// transcript the mapper cannot take breaks it.
class _BreaksInsideTheOpen extends _FixedHermesConfigController {
  _BreaksInsideTheOpen(super.initialConfig);

  @override
  String documentTrustPrincipalId() => throw StateError('socket closed');
}

/// A connection edit under way: no session action is admitted.
class _AdmitsNoOpen extends _FixedHermesConfigController {
  _AdmitsNoOpen(super.initialConfig);

  @override
  int? captureSessionActionAdmission() => null;
}

class _SeededSelectedModel extends SelectedModel {
  _SeededSelectedModel(this.initialModel);

  final Model initialModel;

  @override
  Model? build() => initialModel;
}

class _TestModels extends Models {
  _TestModels(this.models);

  final List<Model> models;

  @override
  Future<List<Model>> build() async => models;
}

class _FailingModels extends Models {
  @override
  Future<List<Model>> build() async => throw StateError('models unavailable');
}

/// Signed out without reading storage: opening a session builds the selected
/// model, whose auth readiness would otherwise need the Hive boxes.
class _SignedOutAuthStateManager extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);
}
