import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart'
    show openWebUiStorageOpenOverrides, signedInToLibreChat;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/widgets/chat_share_sheet.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatShareForbiddenException;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_provenance.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/utility_components.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';

class _RecordingShareApiService extends ApiService {
  _RecordingShareApiService({this.serverShareId})
    : super(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  int shareCalls = 0;
  int deleteCalls = 0;
  int reads = 0;

  /// What making and deleting a link fail with.
  Object? changeError;
  final sharedConversationIds = <String>[];
  final deletedConversationIds = <String>[];

  /// The chat's link as its server holds it.
  String? serverShareId;

  /// How many reads of the chat fail before one is answered, as offline.
  int unansweredReads = 0;

  /// What such a read fails with.
  Object readError = StateError('offline');

  /// While set, reads of the chat wait for it.
  Completer<void>? heldReads;

  /// While set, making and deleting a link wait for it.
  Completer<void>? heldChange;

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    reads += 1;
    await heldReads?.future;
    if (unansweredReads > 0) {
      unansweredReads -= 1;
      throw readError;
    }
    return <String, dynamic>{'id': id, 'share_id': serverShareId};
  }

  @override
  Future<String?> shareConversation(String id) async {
    shareCalls += 1;
    await heldChange?.future;
    if (changeError case final error?) throw error;
    sharedConversationIds.add(id);
    return 'share-$shareCalls';
  }

  @override
  Future<void> deleteSharedConversation(String id) async {
    deleteCalls += 1;
    await heldChange?.future;
    if (changeError case final error?) throw error;
    deletedConversationIds.add(id);
  }
}

class _TestConversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];

  @override
  Future<PullResult?> refresh({
    bool includeFolders = false,
    bool forceFresh = false,
  }) async => null;
}

class _RecordingShareAction {
  int shareCalls = 0;
  String? lastText;

  Future<ShareResult> share(ShareParams params) async {
    shareCalls += 1;
    lastText = params.text;
    return const ShareResult('success', ShareResultStatus.success);
  }
}

const _testUser = User(
  id: 'user-1',
  username: 'user',
  email: 'user@example.com',
  role: 'user',
);

const _testServer = ServerConfig(
  id: 'test',
  name: 'Test',
  url: 'https://example.com',
);

final _presentResultSheetChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentResultSheet',
  NativeSheetHostApi.pigeonChannelCodec,
);

/// Overrides for a signed-in session, so the chat's audience can be opened.
List<Override> _signedInOverrides(ApiService api, {bool shares = true}) => [
  isAuthenticatedProvider2.overrideWithValue(true),
  // Open WebUI's `chat.share`, which making or updating a link takes.
  userPermissionsProvider.overrideWith(
    (ref) async => {
      'chat': {'share': shares},
    },
  ),
  apiServiceProvider.overrideWithValue(api),
  currentUserProvider2.overrideWithValue(_testUser),
  activeServerProvider.overrideWithValue(const AsyncData(_testServer)),
  conversationsProvider.overrideWith(_TestConversations.new),
];

Conversation _chat({String? shareId}) => Conversation(
  id: 'chat-1',
  title: 'Shared chat',
  createdAt: DateTime.utc(2026, 4, 26),
  updatedAt: DateTime.utc(2026, 4, 26),
  shareId: shareId,
);

Future<void> _pumpSignedInSheet(
  WidgetTester tester, {
  required ApiService api,
  required Conversation conversation,
  bool shares = true,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: _signedInOverrides(api, shares: shares),
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ChatShareSheet(conversation: conversation)),
      ),
    ),
  );
  await tester.pump();
}

/// Lets a transient toast run out so no timer outlives the test.
Future<void> _settleToasts(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (
          MethodCall methodCall,
        ) async {
          if (methodCall.method == 'Clipboard.setData') {
            return null;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('a chat its server does not have yet says so on '
        '${platform.name}, with no sheet and nothing asked', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      NativeSheetBridge.instance.debugIsIOSOverride =
          platform == TargetPlatform.iOS;
      final nativeSheets = <Object?>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentResultSheetChannel,
        (message) async {
          nativeSheets.add(message);
          return <Object?>[null];
        },
      );
      try {
        final api = _RecordingShareApiService();
        final chat = withChatStorageProvenance(
          _chat().copyWith(id: 'local:tides'),
          ChatStorageKind.openWebUi,
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: _signedInOverrides(api),
            child: MaterialApp(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showChatShareSheet(
                      context: context,
                      conversation: chat,
                    ),
                    child: const Text('Share'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Share'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text(l10n.chatShareUnavailableUnsent), findsOneWidget);
        expect(find.byType(ChatShareSheet), findsNothing);
        check(nativeSheets).isEmpty();
        check(api.shareCalls).equals(0);
        check(api.reads).equals(0);
        await _settleToasts(tester);
      } finally {
        messenger.setMockDecodedMessageHandler<Object?>(
          _presentResultSheetChannel,
          null,
        );
        NativeSheetBridge.instance.debugIsIOSOverride = null;
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  for (final (since, deleted) in [
    ('made on the server is shared under the id it has now', false),
    ('deleted is said to be gone', true),
  ]) {
    testWidgets('a chat whose menu was open while it was $since', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await tester.runAsync(() async {
        if (deleted) return;
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'tides',
                title: 'Tides',
                createdAt: 1,
                updatedAt: 1,
              ),
            );
        await db.syncMetaDao.setChatRemapTarget('local:tides', 'tides');
      });
      final api = _RecordingShareApiService();
      final asTheMenuHasIt = withChatStorageProvenance(
        _chat().copyWith(id: 'local:tides'),
        ChatStorageKind.openWebUi,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            ..._signedInOverrides(api),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showChatShareSheet(
                    context: context,
                    conversation: asTheMenuHasIt,
                  ),
                  child: const Text('Share'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Share'));
      await tester.runAsync(pumpEventQueue);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.text(l10n.chatShareUnavailableUnsent), findsNothing);
      if (deleted) {
        expect(find.text(l10n.notificationDeviceChatGone), findsOneWidget);
        expect(find.byType(ChatShareSheet), findsNothing);
        await _settleToasts(tester);
        return;
      }
      check(
        tester
            .widget<ChatShareSheet>(find.byType(ChatShareSheet))
            .conversation
            .id,
      ).equals('tides');
    });
  }

  group('a LibreChat chat', () {
    final conversation = withChatStorageProvenance(
      stampLibreChatProvenance(_chat()),
      ChatStorageKind.libreChat,
    );

    Future<void> pumpSheet(
      WidgetTester tester,
      Future<String?> Function(dynamic ref, String conversationId) lookUp, {
      bool canPublish = true,
      Future<LibreChatCapabilities>? capabilities,
      Conversation? chat,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            conversationsProvider.overrideWith(_TestConversations.new),
            libreChatSessionProvider.overrideWithBuild(
              (_, _) => signedInToLibreChat(),
            ),
            libreChatCapabilitiesProvider.overrideWith(
              (ref) async =>
                  await capabilities ??
                  LibreChatCapabilities(sharedLinks: canPublish),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ChatShareSheet(
                conversation: chat ?? conversation,
                lookUpLibreChatLink: lookUp,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    ConduitButton copyButton(WidgetTester tester) =>
        tester.widget<ConduitButton>(find.byKey(const Key('chat-share-copy')));

    testWidgets('shows a link made elsewhere before anything is copied', (
      tester,
    ) async {
      final lookUp = Completer<String?>();
      await pumpSheet(tester, (_, _) => lookUp.future);

      // Nothing can be copied or shared until the server has answered.
      check(copyButton(tester).onPressed).isNull();
      check(
        tester
            .widget<ConduitButton>(find.byKey(const Key('chat-share-system')))
            .onPressed,
      ).isNull();

      lookUp.complete('web');
      await tester.pump();
      check(copyButton(tester).onPressed).isNotNull();
      expect(find.text(l10n.updateAndCopyLink), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsOneWidget);
    });

    testWidgets('a link it may not update is copied as it is, and can '
        'still be deleted', (tester) async {
      await pumpSheet(
        tester,
        (_, _) async => 'web',
        canPublish: false,
        chat: conversation.copyWith(shareId: 'web'),
      );
      await tester.pump();
      check(copyButton(tester).text).equals(l10n.copyLink);
      expect(find.byKey(const Key('chat-share-system')), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsOneWidget);
    });

    testWidgets('without a link and the right to make one, says so once the '
        'server has said both', (tester) async {
      final lookUp = Completer<String?>();
      final capabilities = Completer<LibreChatCapabilities>();
      await pumpSheet(
        tester,
        (_, _) => lookUp.future,
        capabilities: capabilities.future,
      );
      expect(find.text(l10n.libraryAccessAccountCantShare), findsNothing);

      lookUp.complete('');
      await tester.pump();
      expect(find.text(l10n.libraryAccessAccountCantShare), findsNothing);

      capabilities.complete(const LibreChatCapabilities());
      await tester.pump();
      expect(find.text(l10n.libraryAccessAccountCantShare), findsOneWidget);
      expect(find.text(l10n.shareChatDescription), findsNothing);
    });

    testWidgets('offers to make a link when its rights cannot be read', (
      tester,
    ) async {
      final capabilities = Completer<LibreChatCapabilities>();
      await pumpSheet(
        tester,
        (_, _) async => '',
        capabilities: capabilities.future,
      );
      capabilities.completeError(StateError('offline'));
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.libraryAccessAccountCantShare), findsNothing);
      check(copyButton(tester).onPressed).isNotNull();
    });

    testWidgets('asks through the app, which outlives the sheet', (
      tester,
    ) async {
      Object? asker;
      await pumpSheet(tester, (ref, _) async {
        asker = ref;
        return null;
      });
      await tester.pump();
      // An answer that arrives after the sheet closes is still recorded.
      check(asker).isA<ProviderContainer>();
    });

    testWidgets('keeps what the chat knows when the server cannot say', (
      tester,
    ) async {
      await pumpSheet(tester, (_, _) async => throw StateError('offline'));
      await tester.pump();
      check(copyButton(tester).onPressed).isNotNull();
      expect(find.text(l10n.copyLink), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsNothing);
    });
  });

  group('an Open WebUI chat opened with its list summary', () {
    // The list's summary never carries the chat's link.
    final summary = _chat();

    ConduitButton copyButton(WidgetTester tester) =>
        tester.widget<ConduitButton>(find.byKey(const Key('chat-share-copy')));

    testWidgets('offers the link its server has, never a first share', (
      tester,
    ) async {
      final api = _RecordingShareApiService(serverShareId: 'web-link');
      await _pumpSignedInSheet(tester, api: api, conversation: summary);
      await tester.pump();

      check(copyButton(tester).onPressed).isNotNull();
      expect(find.text(l10n.updateAndCopyLink), findsOneWidget);
      expect(find.text(l10n.copyLink), findsNothing);
      expect(find.text(l10n.shareChatExisting), findsOneWidget);
      expect(find.byKey(const Key('chat-share-audience')), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsOneWidget);
    });

    testWidgets('names a chat still called New Chat in the app\'s language '
        'where its audience is set', (tester) async {
      tester.platformDispatcher.localesTestValue = const [Locale('de')];
      addTearDown(tester.platformDispatcher.clearLocalesTestValue);
      await _pumpSignedInSheet(
        tester,
        api: _RecordingShareApiService(serverShareId: 'web-link'),
        conversation: _chat().copyWith(title: 'New Chat'),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('chat-share-audience')));
      await tester.pumpAndSettle();
      expect(find.text('Neuer Chat'), findsOneWidget);
      expect(find.text('New Chat'), findsNothing);
    });

    testWidgets('without a link and the right to make one, says so', (
      tester,
    ) async {
      final api = _RecordingShareApiService();
      await _pumpSignedInSheet(
        tester,
        api: api,
        conversation: summary,
        shares: false,
      );
      await tester.pump();

      expect(find.text(l10n.libraryAccessAccountCantShare), findsOneWidget);
      expect(find.text(l10n.shareChatDescription), findsNothing);
      expect(find.byKey(const Key('chat-share-copy')), findsNothing);
    });

    testWidgets('offers a first share for a chat without a link', (
      tester,
    ) async {
      final api = _RecordingShareApiService();
      await _pumpSignedInSheet(tester, api: api, conversation: summary);
      await tester.pump();

      check(copyButton(tester).onPressed).isNotNull();
      expect(find.text(l10n.copyLink), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsNothing);
    });

    testWidgets(
      'copying after the server could not say hands out a link it did not '
      'show as it is',
      (tester) async {
        final api = _RecordingShareApiService(serverShareId: 'web-link')
          ..unansweredReads = 1;
        String? copied;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map)['text'] as String?;
              }
              return null;
            });
        await _pumpSignedInSheet(tester, api: api, conversation: summary);
        await tester.pump();
        expect(find.text(l10n.copyLink), findsOneWidget);

        await tester.tap(find.text(l10n.copyLink));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Not snapshotted again: its recipients would see newer messages
        // unasked.
        check(api.shareCalls).equals(0);
        check(copied).equals('https://example.com/s/web-link');
        expect(find.text(l10n.updateAndCopyLink), findsOneWidget);
        expect(find.byKey(const Key('chat-share-delete')), findsOneWidget);
        await _settleToasts(tester);
      },
    );

    testWidgets('a link cannot be deleted until the server has answered', (
      tester,
    ) async {
      final held = Completer<void>();
      final api = _RecordingShareApiService(serverShareId: 'existing-share')
        ..heldReads = held;
      await _pumpSignedInSheet(
        tester,
        api: api,
        conversation: _chat(shareId: 'existing-share'),
      );

      final delete = find.byKey(const Key('chat-share-delete'));
      check(tester.widget<UtilityRow>(delete).enabled).isFalse();
      await tester.tap(delete);
      await tester.pump();
      check(api.deleteCalls).equals(0);

      held.complete();
      await tester.pump();
      check(tester.widget<UtilityRow>(delete).enabled).isTrue();
      await tester.tap(delete);
      await tester.pump();
      check(api.deleteCalls).equals(1);
      expect(find.byKey(const Key('chat-share-delete')), findsNothing);
      await _settleToasts(tester);
    });

    testWidgets('offline, shows the link the stored chat holds', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: summary.id,
              title: summary.title,
              createdAt: 1,
              updatedAt: 1,
              shareId: const Value('stored-link'),
            ),
          );
      final api = _RecordingShareApiService(serverShareId: 'stored-link')
        ..unansweredReads = 1;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ..._signedInOverrides(api),
            appDatabaseProvider.overrideWithValue(db),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: ChatShareSheet(conversation: summary)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text(l10n.updateAndCopyLink), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsOneWidget);
    });

    testWidgets('the native iOS sheet knows the link before it shows', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final requests = <PlatformNativeSheetResultRequest>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentResultSheetChannel,
        (message) async {
          requests.add(
            (message! as List<Object?>).single!
                as PlatformNativeSheetResultRequest,
          );
          return <Object?>[null];
        },
      );
      try {
        final api = _RecordingShareApiService(serverShareId: 'web-link');
        await tester.pumpWidget(
          ProviderScope(
            overrides: _signedInOverrides(api),
            child: MaterialApp(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showChatShareSheet(
                      context: context,
                      conversation: summary,
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump();

        final shown = requests.single.root;
        check([
          for (final section in shown.sections)
            [for (final item in section.items) item.id],
        ]).deepEquals([
          ['copy-link', 'share-link'],
          ['audience'],
          ['delete-link'],
        ]);
        check(shown.sections.first.items.first.title)
            .equals(l10n.updateAndCopyLink);
        check(shown.subtitle).equals(l10n.shareChatExisting);
      } finally {
        messenger.setMockDecodedMessageHandler<Object?>(
          _presentResultSheetChannel,
          null,
        );
        NativeSheetBridge.instance.debugIsIOSOverride = null;
        debugDefaultTargetPlatformOverride = null;
        PlatformUiCapabilities.debugIOSMajorVersionOverride = null;
      }
    });

    Future<void> openNativeWhereItMayNotShare(
      WidgetTester tester,
      String? serverShareId,
      void Function(List<PlatformNativeSheetResultRequest> requests) verify, {
      Future<LibreChatCapabilities>? libreChat,
    }) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final requests = <PlatformNativeSheetResultRequest>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentResultSheetChannel,
        (message) async {
          requests.add(
            (message! as List<Object?>).single!
                as PlatformNativeSheetResultRequest,
          );
          return <Object?>[null];
        },
      );
      try {
        final api = _RecordingShareApiService(serverShareId: serverShareId);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ..._signedInOverrides(api, shares: false),
              if (libreChat != null) ...[
                libreChatSessionProvider.overrideWithBuild(
                  (_, _) => signedInToLibreChat(),
                ),
                libreChatCapabilitiesProvider.overrideWith((_) => libreChat),
              ],
            ],
            child: MaterialApp(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showChatShareSheet(
                      context: context,
                      conversation: libreChat == null
                          ? summary
                          : withChatStorageProvenance(
                              stampLibreChatProvenance(summary),
                              ChatStorageKind.libreChat,
                            ),
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump();
        if (libreChat != null) await tester.pump(const Duration(seconds: 6));

        verify(requests);
        await _settleToasts(tester);
      } finally {
        messenger.setMockDecodedMessageHandler<Object?>(
          _presentResultSheetChannel,
          null,
        );
        NativeSheetBridge.instance.debugIsIOSOverride = null;
        debugDefaultTargetPlatformOverride = null;
        PlatformUiCapabilities.debugIOSMajorVersionOverride = null;
      }
    }

    testWidgets('the native iOS sheet copies the link as it is where the '
        'account may not share', (tester) async {
      await openNativeWhereItMayNotShare(tester, 'web-link', (requests) {
        final shown = requests.single.root;
        check([
          for (final section in shown.sections)
            [for (final item in section.items) item.id],
        ]).deepEquals([
          ['copy-link-as-is', 'share-link-as-is'],
          ['audience'],
          ['delete-link'],
        ]);
        check(shown.sections.first.items.first.title).equals(l10n.copyLink);
        check(shown.subtitle).equals(l10n.shareChatExisting);
      });
    });

    testWidgets('the native iOS sheet stays away and the reason is said where '
        'there is neither a link nor the right to make one', (tester) async {
      await openNativeWhereItMayNotShare(tester, null, (requests) {
        check(requests).isEmpty();
        expect(find.text(l10n.libraryAccessAccountCantShare), findsOneWidget);
      });
    });

    for (final late in [true, false]) {
      testWidgets(
        'for LibreChat, rights that ${late ? 'come too late leave the sheet' : 'say '
                  'no are told as that'}',
        (tester) async {
          final rights = Completer<LibreChatCapabilities>();
          Timer(Duration(seconds: late ? 7 : 1), () {
            rights.complete(LibreChatCapabilities(sharedLinks: late));
          });
          await openNativeWhereItMayNotShare(tester, null, (requests) {
            check(requests).length.equals(late ? 1 : 0);
            expect(
              find.text(l10n.libraryAccessAccountCantShare),
              late ? findsNothing : findsOneWidget,
            );
          }, libreChat: rights.future);
        },
      );
    }
  });

  testWidgets('copying an existing share re-snapshots every time', (
    tester,
  ) async {
    final api = _RecordingShareApiService(serverShareId: 'existing-share');
    final conversation = Conversation(
      id: 'chat-1',
      title: 'Shared chat',
      createdAt: DateTime.utc(2026, 4, 26),
      updatedAt: DateTime.utc(2026, 4, 26),
      shareId: 'existing-share',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(_testUser),
          userPermissionsProvider.overrideWith((ref) async => const {}),
          conversationsProvider.overrideWith(_TestConversations.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ChatShareSheet(conversation: conversation)),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Update and Copy Link'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('Update and Copy Link'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    check(api.shareCalls).equals(2);
  });

  for (final (button, refused) in [
    ('chat-share-copy', l10n.chatShareFailed),
    ('chat-share-system', l10n.chatShareFailed),
    ('chat-share-delete', l10n.deleteSharedLinkFailed),
  ]) {
    testWidgets('$button says whether the server was reached', (tester) async {
      final asked = RequestOptions(path: '/x', method: 'POST');
      for (final (error, said) in [
        (
          DioException.connectionError(requestOptions: asked, reason: 'away'),
          l10n.unableToConnectServer,
        ),
        (StateError('refused'), refused),
        if (button != 'chat-share-delete')
          (
            const ChatShareForbiddenException(),
            l10n.libraryAccessAccountCantShare,
          ),
      ]) {
        final api = _RecordingShareApiService(serverShareId: 'existing-share')
          ..changeError = error;
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [
              isAuthenticatedProvider2.overrideWithValue(true),
              apiServiceProvider.overrideWithValue(api),
              currentUserProvider2.overrideWithValue(_testUser),
              userPermissionsProvider.overrideWith((ref) async => const {}),
              conversationsProvider.overrideWith(_TestConversations.new),
            ],
            child: MaterialApp(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: ChatShareSheet(
                  conversation: _chat().copyWith(shareId: 'existing-share'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(Key(button)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text(said), findsOneWidget);
        await _settleToasts(tester);
      }
    });
  }

  testWidgets('Copy Link says that the server was not reached, over the '
      'sheet, when it could not say what link there is', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    final api = _RecordingShareApiService(serverShareId: 'existing-share')
      ..unansweredReads = 100
      ..readError = DioException.connectionError(
        requestOptions: RequestOptions(path: '/x'),
        reason: 'refused',
      );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(_testUser),
          userPermissionsProvider.overrideWith((ref) async => const {}),
          conversationsProvider.overrideWith(_TestConversations.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => ChatShareSheet(
                    conversation: _chat().copyWith(shareId: 'existing-share'),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const Key('chat-share-copy')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text(l10n.unableToConnectServer).hitTestable(), findsOneWidget);
    expect(api.shareCalls, 0);
    await _settleToasts(tester);
  });

  for (final (key, said) in [
    ('chat-share-copy', l10n.sharedChatCopied),
    ('chat-share-delete', l10n.sharedLinkDeleted),
  ]) {
    testWidgets('$key: the sheet stays for a tapped notification while the '
        'link changes, and its end is said also once it was closed by hand', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final api = _RecordingShareApiService(serverShareId: 'existing-share');
      await tester.pumpWidget(
        ProviderScope(
          overrides: _signedInOverrides(api),
          child: MaterialApp(
            navigatorKey: NavigationService.navigatorKey,
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(),
          ),
        ),
      );
      final sheet = find.byType(ChatShareSheet);
      Future<void> press() async {
        api.heldChange = Completer<void>();
        showChatShareSheet(
          context: NavigationService.context!,
          conversation: _chat().copyWith(shareId: 'existing-share'),
        ).ignore();
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        await tester.tap(find.byKey(Key(key)));
        await tester.pump();
      }

      await press();
      expect(NavigationService.closeOverChat(), isFalse);
      expect(sheet, findsOneWidget);
      api.heldChange!.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(said), findsOneWidget);
      expect(NavigationService.closeOverChat(), isTrue);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(sheet, findsNothing);
      await _settleToasts(tester);

      await press();
      NavigationService.navigator!.pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(sheet, findsNothing);
      api.heldChange!.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(said), findsOneWidget);
      await _settleToasts(tester);
    });
  }

  testWidgets('platform share uses the latest re-snapshotted URL', (
    tester,
  ) async {
    final api = _RecordingShareApiService(serverShareId: 'existing-share');
    final shareAction = _RecordingShareAction();
    final conversation = Conversation(
      id: 'chat-1',
      title: 'Shared chat',
      createdAt: DateTime.utc(2026, 4, 26),
      updatedAt: DateTime.utc(2026, 4, 26),
      shareId: 'existing-share',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(_testUser),
          userPermissionsProvider.overrideWith((ref) async => const {}),
          conversationsProvider.overrideWith(_TestConversations.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ChatShareSheet(
              conversation: conversation,
              share: shareAction.share,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Share…'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    check(api.shareCalls).equals(1);
    check(shareAction.shareCalls).equals(1);
    check(shareAction.lastText).equals('https://example.com/s/share-1');
  });

  testWidgets('sharing a scoped collision never mutates native Hermes', (
    tester,
  ) async {
    final api = _RecordingShareApiService(serverShareId: 'existing-share');
    const rawId = 'local:hermes_share-collision';
    final selected = withChatStorageProvenance(
      Conversation(
        id: rawId,
        title: 'Server row',
        createdAt: DateTime.utc(2026, 4, 26),
        updatedAt: DateTime.utc(2026, 4, 26),
        shareId: 'existing-share',
      ),
      ChatStorageKind.openWebUi,
    );
    final native = markNativeHermesConversation(
      Conversation(
        id: rawId,
        title: 'Native Hermes',
        createdAt: DateTime.utc(2026, 4, 26),
        updatedAt: DateTime.utc(2026, 4, 26),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(_testUser),
          userPermissionsProvider.overrideWith((ref) async => const {}),
          conversationsProvider.overrideWith(_TestConversations.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ChatShareSheet(conversation: selected)),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatShareSheet)),
    );
    container.read(activeConversationProvider.notifier).set(native);
    await tester.pump();

    await tester.tap(find.text('Update and Copy Link'));
    await tester.pump(const Duration(milliseconds: 100));

    check(api.sharedConversationIds).deepEquals(<String>[rawId]);
    check(identical(container.read(activeConversationProvider), native))
        .isTrue();
    check(
      isNativeHermesConversation(container.read(activeConversationProvider)),
    ).isTrue();
  });

  testWidgets('deleting a scoped share never mutates native Hermes', (
    tester,
  ) async {
    final api = _RecordingShareApiService(serverShareId: 'existing-share');
    const rawId = 'local:hermes_delete-share-collision';
    final selected = withChatStorageProvenance(
      Conversation(
        id: rawId,
        title: 'Server row',
        createdAt: DateTime.utc(2026, 4, 26),
        updatedAt: DateTime.utc(2026, 4, 26),
        shareId: 'existing-share',
      ),
      ChatStorageKind.openWebUi,
    );
    final native = markNativeHermesConversation(
      Conversation(
        id: rawId,
        title: 'Native Hermes',
        createdAt: DateTime.utc(2026, 4, 26),
        updatedAt: DateTime.utc(2026, 4, 26),
        shareId: 'native-share',
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(_testUser),
          userPermissionsProvider.overrideWith((ref) async => const {}),
          conversationsProvider.overrideWith(_TestConversations.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ChatShareSheet(conversation: selected)),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatShareSheet)),
    );
    container.read(activeConversationProvider.notifier).set(native);
    await tester.pump();

    final deleteRow = find.byKey(const Key('chat-share-delete'));
    expect(
      find.descendant(
        of: deleteRow,
        matching: find.text(l10n.shareChatDeleteLink),
      ),
      findsOneWidget,
    );
    await tester.tap(deleteRow);
    await tester.pump(const Duration(milliseconds: 100));

    check(api.deletedConversationIds).deepEquals(<String>[rawId]);
    check(identical(container.read(activeConversationProvider), native))
        .isTrue();
    check(container.read(activeConversationProvider)?.shareId)
        .equals('native-share');
    check(
      isNativeHermesConversation(container.read(activeConversationProvider)),
    ).isTrue();
  });

  testWidgets(
    'an existing link lists Copy and Share, then Who has access, then Delete '
    'last',
    (tester) async {
      await _pumpSignedInSheet(
        tester,
        api: _RecordingShareApiService(serverShareId: 'existing-share'),
        conversation: _chat(shareId: 'existing-share'),
      );
      await tester.pump();

      final copy = find.byKey(const Key('chat-share-copy'));
      final share = find.byKey(const Key('chat-share-system'));
      final audience = find.byKey(const Key('chat-share-audience'));
      final delete = find.byKey(const Key('chat-share-delete'));
      for (final row in [copy, share, audience, delete]) {
        expect(row, findsOneWidget);
      }
      expect(
        find.descendant(
          of: audience,
          matching: find.text(l10n.chatShareAudience),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: audience,
          matching: find.text(l10n.chatShareAudienceDescription),
        ),
        findsOneWidget,
      );
      // Delete reads as the action with what it means under it, as on the
      // native sheet, not as one run-on title.
      final deleteRow = tester.widget<UtilityRow>(delete);
      check(deleteRow.title).equals(l10n.shareChatDeleteLink);
      check(deleteRow.subtitle).equals(l10n.shareChatDeleteAndCreate);
      check(l10n.chatShareAudience).equals('Who Has Access');
      check(l10n.chatShareAudienceDescription)
          .equals('Choose who can open this chat');

      final tops = [
        for (final row in [copy, share, audience, delete])
          tester.getTopLeft(row).dy,
      ];
      check(tops[0]).isLessThan(tops[1]);
      check(tops[1]).isLessThan(tops[2]);
      check(tops[2]).isLessThan(tops[3]);

      final audienceSemantics = tester.getSemantics(audience);
      check(audienceSemantics.flagsCollection.isButton).isTrue();
      check(audienceSemantics.label).contains(l10n.chatShareAudience);
    },
  );

  testWidgets('on iOS, Who has access appears as soon as a link is created', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
    try {
      final api = _RecordingShareApiService();
      await _pumpSignedInSheet(tester, api: api, conversation: _chat());

      expect(find.byKey(const Key('chat-share-audience')), findsNothing);
      expect(find.byKey(const Key('chat-share-delete')), findsNothing);

      await tester.tap(find.text(l10n.copyLink));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      check(api.shareCalls).equals(1);
      expect(find.byKey(const Key('chat-share-audience')), findsOneWidget);
      expect(find.text(l10n.chatShareAudience), findsOneWidget);
      expect(find.byKey(const Key('chat-share-delete')), findsOneWidget);
      expect(find.text(l10n.updateAndCopyLink), findsOneWidget);
      check(tester.getTopLeft(find.byKey(const Key('chat-share-audience'))).dy)
          .isLessThan(
            tester.getTopLeft(find.byKey(const Key('chat-share-delete'))).dy,
          );

      await _settleToasts(tester);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = null;
    }
  });

  testWidgets(
    'the native iOS sheet comes back with Who has access after creating a '
    'link, Delete last',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      NativeSheetBridge.instance.debugIsIOSOverride = true;
      final requests = <PlatformNativeSheetResultRequest>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<Object?>(
        _presentResultSheetChannel,
        (message) async {
          requests.add(
            (message! as List<Object?>).single!
                as PlatformNativeSheetResultRequest,
          );
          // Copy the link from the first sheet, then close the second one.
          return <Object?>[
            if (requests.length == 1)
              PlatformNativeSheetActionResult(
                actionId: 'copy-link',
                values: const <String, Object?>{},
              )
            else
              null,
          ];
        },
      );
      try {
        final api = _RecordingShareApiService();
        await tester.pumpWidget(
          ProviderScope(
            overrides: _signedInOverrides(api),
            child: MaterialApp(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showChatShareSheet(
                      context: context,
                      conversation: _chat(),
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));

        check(api.shareCalls).equals(1);
        check(requests).length.equals(2);

        List<List<String>> sectionIds(PlatformNativeSheetResultRequest r) => [
          for (final section in r.root.sections)
            [for (final item in section.items) item.id],
        ];

        check(sectionIds(requests.first)).deepEquals([
          ['copy-link', 'share-link'],
        ]);
        check(sectionIds(requests.last)).deepEquals([
          ['copy-link', 'share-link'],
          ['audience'],
          ['delete-link'],
        ]);
        final audience = requests.last.root.sections[1].items.single;
        check(audience.title).equals(l10n.chatShareAudience);
        check(audience.subtitle).equals(l10n.chatShareAudienceDescription);
        check(requests.last.root.sections.last.items.single.destructive)
            .isTrue();
        // The returning sheet confirms the copy, since a toast would sit
        // behind it.
        check(requests.last.root.subtitle).equals(l10n.sharedChatCopied);
        check(requests.last.root.sections.first.items.first.title)
            .equals(l10n.updateAndCopyLink);
      } finally {
        messenger.setMockDecodedMessageHandler<Object?>(
          _presentResultSheetChannel,
          null,
        );
        NativeSheetBridge.instance.debugIsIOSOverride = null;
        debugDefaultTargetPlatformOverride = null;
        PlatformUiCapabilities.debugIOSMajorVersionOverride = null;
      }
    },
  );
}
