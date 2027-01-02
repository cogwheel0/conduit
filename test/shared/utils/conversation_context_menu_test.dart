import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/native_database.dart';

Widget _buildHarness(Widget child) {
  return MaterialApp(
    theme: AppTheme.light(TweakcnThemes.t3Chat),
    home: Scaffold(body: Center(child: child)),
  );
}

final _chat = Conversation(
  id: 'srv-chat',
  title: 'Seeds',
  createdAt: DateTime.utc(2026, 11, 1),
  updatedAt: DateTime.utc(2026, 11, 1),
);

final class _Listed extends Conversations {
  @override
  Future<List<Conversation>> build() async => [_chat];
}

final class _Demo extends ReviewerMode {
  _Demo(this.on);

  final bool Function() on;

  @override
  bool build() => on();
}

/// The account's client, noting each new title.
final class _Client extends ApiService {
  _Client(this.titled)
    : super(
        serverConfig: const ServerConfig(
          id: 'garden',
          name: 'Garden server',
          url: 'https://garden.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final void Function(String? title) titled;

  @override
  Future<void> markConversationUnread(String id) async => changes.add('Unread');

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async => titled(title);

  final changes = <String>[];

  /// What pinning fails with, when it does.
  Object? pinFails;

  @override
  Future<void> pinConversation(String id, bool pinned) async {
    if (pinFails case final error?) throw error;
    changes.add('Pin $pinned');
  }

  @override
  Future<void> archiveConversation(String id, bool archived) async =>
      changes.add('Archive $archived');

  @override
  Future<(List<Map<String, dynamic>>, bool)> getFolders({
    ApiAuthSnapshot? authSnapshot,
  }) async => (const <Map<String, dynamic>>[], true);

  /// The folder being made, answered when the test says so.
  final folderMade = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> createFolder({
    ApiAuthSnapshot? authSnapshot,
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) {
    changes.add('Make $name');
    return folderMade.future;
  }

  /// What moving fails with, when it does.
  Object? moveFails;

  @override
  Future<void> moveConversationToFolder(
    String id,
    String? folderId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (moveFails case final error?) throw error;
    changes.add('Move to $folderId');
  }
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('bypasses the platform wrapper when there are no actions', (
    tester,
  ) async {
    await tester.pumpWidget(
      _buildHarness(
        const ConduitContextMenu(
          actions: <ConduitContextMenuAction>[],
          child: Text('Child'),
        ),
      ),
    );

    expect(find.text('Child'), findsOneWidget);
    expect(find.byType(GestureDetector), findsNothing);
  });

  testWidgets('wraps the child when actions are available', (tester) async {
    await tester.pumpWidget(
      _buildHarness(
        ConduitContextMenu(
          actions: [
            ConduitContextMenuAction(
              cupertinoIcon: CupertinoIcons.doc_on_clipboard,
              materialIcon: Icons.copy,
              label: 'Copy',
              onSelected: () async {},
            ),
          ],
          child: const Text('Child'),
        ),
      ),
    );

    expect(find.text('Child'), findsOneWidget);
    expect(find.byType(AdaptiveContextMenu), findsOneWidget);
  });

  testWidgets('secondary click opens and runs the existing action on iOS', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    final events = <String>[];

    await tester.pumpWidget(
      _buildHarness(
        ConduitContextMenu(
          actions: [
            ConduitContextMenuAction(
              cupertinoIcon: CupertinoIcons.doc_on_clipboard,
              materialIcon: Icons.copy,
              label: 'Copy',
              onBeforeClose: () => events.add('before-close'),
              onSelected: () async => events.add('selected'),
            ),
          ],
          child: const Text('Child'),
        ),
      ),
    );

    await tester.tap(find.text('Child'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);

    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(events, ['before-close', 'selected']);
  });

  testWidgets('does not build lazy top widget before the menu opens', (
    tester,
  ) async {
    var buildCount = 0;

    await tester.pumpWidget(
      _buildHarness(
        ConduitContextMenu(
          actions: [
            ConduitContextMenuAction(
              cupertinoIcon: CupertinoIcons.doc_on_clipboard,
              materialIcon: Icons.copy,
              label: 'Copy',
              onSelected: () async {},
            ),
          ],
          topWidgetBuilder: (_) {
            buildCount++;
            return const Text('Top widget');
          },
          child: const Text('Child'),
        ),
      ),
    );

    expect(find.text('Child'), findsOneWidget);
    expect(find.text('Top widget'), findsNothing);
    expect(buildCount, 0);
  });

  testWidgets('builds the chat preview surface only after a long press', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 27;
    PlatformUiCapabilities.debugNativeIOS26Override = true;

    await tester.pumpWidget(
      _buildHarness(
        ConduitContextMenu(
          actions: [
            ConduitContextMenuAction(
              cupertinoIcon: CupertinoIcons.doc_on_clipboard,
              sfSymbol: 'doc.on.clipboard',
              materialIcon: Icons.copy,
              label: 'Copy',
              onSelected: () async {},
            ),
          ],
          previewBuilder: buildConversationTileContextPreview,
          child: ConversationTile(
            title: 'Preview chat',
            pinned: false,
            selected: false,
            isLoading: false,
            onTap: () {},
          ),
        ),
      ),
    );

    expect(find.byType(NativeContextMenu), findsNothing);
    expect(find.byType(CupertinoContextMenu), findsOneWidget);

    const previewKey = ValueKey<String>(
      'conversation-tile-context-preview-background',
    );
    expect(find.byKey(previewKey), findsNothing);

    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Preview chat')),
    );
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(previewKey), findsOneWidget);

    await gesture.up();
    await tester.pumpAndSettle();
  });

  /// Shows [_chat]'s menu, whose client [client] makes, and gives what its
  /// action [label] runs.
  Future<({ProviderContainer container, ConduitContextMenuAction action})>
  pumpAction(
    WidgetTester tester,
    String label,
    ApiService? Function(Ref ref) client, {
    AppDatabase? database,
    Future<ServerConfig?>? server,
    Object Function()? owner,
    bool folders = false,
  }) async {
    late ProviderContainer container;
    late ConduitContextMenuAction action;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          currentUserProvider2.overrideWithValue(null),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          conversationsProvider.overrideWith(_Listed.new),
          activeServerProvider.overrideWith((ref) => server ?? Future.value()),
          apiServiceProvider.overrideWith(client),
          if (folders) foldersAvailableProvider.overrideWithValue(true),
          if (owner != null)
            chatRefusalOwnerProvider.overrideWith((ref) => owner()),
        ],
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                action = buildConversationActionsWithFolders(
                  context: context,
                  ref: ref,
                  conversation: _chat,
                  folders: const [],
                  canMarkUnread: true,
                ).firstWhere((action) => action.label == label);
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    );
    await container.read(conversationsProvider.future);
    return (container: container, action: action);
  }

  testWidgets('Delete and Share go while the account may not, and all of it in '
      'the demo', (tester) async {
    var demo = false;
    var permissions = kEveryChatPermission;
    var labels = <String>[];
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        currentUserProvider2.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        openWebUiChatPermissionsProvider.overrideWith((_) => permissions),
        reviewerModeProvider.overrideWith(() => _Demo(() => demo)),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Consumer(
            builder: (context, ref, _) {
              labels = [
                for (final action in buildConversationActionsWithFolders(
                  context: context,
                  ref: ref,
                  conversation: _chat,
                  folders: const [],
                ))
                  action.label,
              ];
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    expect(labels, containsAll(['Delete', 'Share Chat', 'Rename']));

    permissions = (
      delete: false,
      deleteMessage: true,
      edit: true,
      rate: true,
      readAloud: true,
      regenerate: true,
      share: false,
    );
    container.invalidate(openWebUiChatPermissionsProvider);
    await tester.pump();
    expect(labels, contains('Rename'));
    expect(labels, isNot(anyOf(contains('Delete'), contains('Share Chat'))));

    // Nothing stores its chats: none is changed.
    demo = true;
    container.invalidate(reviewerModeProvider);
    await tester.pump();
    expect(labels, isEmpty);
  });

  testWidgets('a rename whose client is rebuilt as the server takes it shows '
      'in the open chat and the list', (tester) async {
    final sent = <String?>[];
    final (:container, action: rename) = await pumpAction(tester, 'Rename', (
      ref,
    ) {
      final client = _Client((title) {
        sent.add(title);
        ref.invalidateSelf();
      });
      ref.onDispose(client.dispose);
      return client;
    });
    container.read(activeConversationProvider.notifier).set(_chat);

    final renaming = rename.onSelected();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'Seed swap');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    await renaming;

    expect(sent, ['Seed swap']);
    expect(container.read(activeConversationProvider)?.title, 'Seed swap');
    expect(
      container.read(conversationsProvider).requireValue.single.title,
      'Seed swap',
    );
  });

  testWidgets('Mark as Unread, waiting for the connection, is sent though the '
      'page has closed', (tester) async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final client = _Client((_) {});
    addTearDown(client.dispose);
    final serverRead = Completer<ServerConfig?>();
    ApiService? inUse;
    final (:container, :action) = await pumpAction(
      tester,
      'Mark as Unread',
      (_) => inUse,
      database: database,
      server: serverRead.future,
    );
    final page = tester.element(find.byType(Scaffold));

    final marking = action.onSelected();
    unawaited(
      Navigator.of(page).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const SizedBox()),
      ),
    );
    await tester.pumpAndSettle();
    inUse = client;
    container.invalidate(apiServiceProvider);
    serverRead.complete(client.serverConfig);
    await pumpDatabaseOperation(tester, () => marking);

    expect(client.changes, ['Unread']);
  });

  testWidgets('a pin the server gave no answer to says that, one it refused '
      'that the pin failed', (tester) async {
    final client = _Client((_) {});
    addTearDown(client.dispose);
    final (container: _, action: pin) = await pumpAction(
      tester,
      'Pin',
      (_) => client,
    );
    final request = RequestOptions(path: '/api/v1/chats/srv-chat/pin');
    for (final (error, said) in [
      (
        DioException.connectionError(requestOptions: request, reason: 'away'),
        'Unable to connect to server. Please check your connection.',
      ),
      (
        DioException.badResponse(
          statusCode: 401,
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 401),
        ),
        'Failed to update pin',
      ),
    ]) {
      client.pinFails = error;
      final pinning = pin.onSelected();
      await tester.pumpAndSettle();
      expect(find.text(said), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await pinning;
    }
  });

  for (final label in ['Pin', 'Archive']) {
    testWidgets('$label, waiting for the chat, is sent though the page has '
        'closed', (tester) async {
      final client = _Client((_) {});
      addTearDown(client.dispose);
      final (:container, action: change) = await pumpAction(
        tester,
        label,
        (_) => client,
      );
      final page = tester.element(find.byType(Scaffold));
      final busy = Completer<void>();
      final save = container
          .read(chatLocksProvider)
          .runExclusive('srv-chat', () => busy.future);

      final changing = change.onSelected();
      unawaited(
        Navigator.of(page).pushReplacement(
          MaterialPageRoute<void>(builder: (_) => const SizedBox()),
        ),
      );
      await tester.pumpAndSettle();
      busy.complete();
      await save;
      await changing;

      expect(client.changes, ['$label true']);
    });
  }

  group('a chat moved into a new folder, whose row goes while the server makes '
      'that', () {
    final failed = lookupAppLocalizations(const Locale('en')).failedToMoveChat;

    /// Asks for it, and takes the page away before the folder is made.
    Future<Future<void> Function()> moveAndLeave(
      WidgetTester tester,
      _Client client,
    ) async {
      addTearDown(client.dispose);
      final (container: _, :action) = await pumpAction(
        tester,
        'Move',
        (_) => client,
        folders: true,
      );
      final page = tester.element(find.byType(Scaffold));
      final moving = action.onSelected();
      await tester.pumpAndSettle();
      await tester.tap(find.text('New Folder'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'Seed swap');
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      check(client.changes).deepEquals(['Make Seed swap']);
      unawaited(
        Navigator.of(page).pushReplacement(
          MaterialPageRoute<void>(builder: (_) => const Scaffold()),
        ),
      );
      await tester.pumpAndSettle();
      return () => moving;
    }

    const made = {'id': 'folder-seeds', 'name': 'Seed swap'};

    testWidgets('is moved', (tester) async {
      final client = _Client((_) {});
      final moved = await moveAndLeave(tester, client);
      client.folderMade.complete(made);
      await tester.pumpAndSettle();
      await moved();
      check(client.changes).deepEquals([
        'Make Seed swap',
        'Move to folder-seeds',
      ]);
    });

    testWidgets('says so where that fails', (tester) async {
      final client = _Client((_) {})..moveFails = StateError('no');
      final moved = await moveAndLeave(tester, client);
      client.folderMade.complete(made);
      await tester.pumpAndSettle();
      check(find.text(failed).evaluate()).length.equals(1);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await moved();
    });

    testWidgets('says so where the folder could not be made', (tester) async {
      final client = _Client((_) {});
      final moved = await moveAndLeave(tester, client);
      client.folderMade.completeError(StateError('no'));
      await tester.pumpAndSettle();
      check(
        find
            .text(
              lookupAppLocalizations(const Locale('en')).failedToCreateFolder,
            )
            .evaluate(),
      ).length.equals(1);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await moved();
      check(client.changes).deepEquals(['Make Seed swap']);
    });

    for (final when in ['the sheet', 'the name', 'the folder']) {
      testWidgets('is left alone, and nothing said, once another account is in '
          'use as $when is waited for', (tester) async {
        var account = Object();
        final client = _Client((_) {})..moveFails = StateError('no');
        addTearDown(client.dispose);
        final (:container, :action) = await pumpAction(
          tester,
          'Move',
          (_) => client,
          owner: () => account,
          folders: true,
        );
        void reached(String now) {
          if (now != when) return;
          account = Object();
          container.invalidate(chatRefusalOwnerProvider);
        }

        final moving = action.onSelected();
        await tester.pumpAndSettle();
        reached('the sheet');
        await tester.tap(find.text('New Folder'));
        await tester.pumpAndSettle();
        final name = find.byType(EditableText);
        check(name.evaluate()).length.equals(when == 'the sheet' ? 0 : 1);
        if (when != 'the sheet') {
          await tester.enterText(name, 'Seed swap');
          reached('the name');
          await tester.tap(find.text('Create'));
          await tester.pumpAndSettle();
        }
        reached('the folder');
        client.folderMade.complete(made);
        await tester.pumpAndSettle();
        await moving;
        check(client.changes)
            .deepEquals([if (when == 'the folder') 'Make Seed swap']);
        check(find.text(failed).evaluate()).isEmpty();
      });
    }
  });
}
