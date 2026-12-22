import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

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
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async => titled(title);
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
    expect(find.byType(GestureDetector), findsOneWidget);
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

  testWidgets('a rename whose client is rebuilt as the server takes it shows '
      'in the open chat and the list', (tester) async {
    final sent = <String?>[];
    late ProviderContainer container;
    late ConduitContextMenuAction rename;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(null),
          currentUserProvider2.overrideWithValue(null),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          conversationsProvider.overrideWith(_Listed.new),
          apiServiceProvider.overrideWith((ref) {
            final client = _Client((title) {
              sent.add(title);
              ref.invalidateSelf();
            });
            ref.onDispose(client.dispose);
            return client;
          }),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                rename = buildConversationActionsWithFolders(
                  context: context,
                  ref: ref,
                  conversation: _chat,
                  folders: const [],
                ).firstWhere((action) => action.label == 'Rename');
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    );
    await container.read(conversationsProvider.future);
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
}
