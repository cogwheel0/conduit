import 'dart:io' show SocketException;

import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the second tap of a double one on + switches nothing, and a '
      'screen reader need not wait', (tester) async {
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(
      DirectConnectionProfile.applePrivateCloudCompute(),
      [DirectRemoteModel(id: kApplePccRemoteModelId)],
    ).single;
    final semantics = tester.ensureSemantics();
    var pageTaps = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(_FixedDiscoveryController.new),
          selectedModelProvider.overrideWithValue(model),
          apiServiceProvider.overrideWithValue(null),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
          directMcpToolsProvider.overrideWith(
            (ref) => [
              for (var i = 0; i < 9; i++) Tool(id: 'tool-$i', name: 'Lantern $i'),
            ],
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            // As the chat page, whose own tap puts the keyboard away.
            body: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => pageTaps++,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ModernChatInput(onSendMessage: (_) {}),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ModernChatInput)),
    );
    List<String> on() => container.read(selectedToolIdsProvider);

    final plus = tester.getCenter(find.byIcon(Icons.add));
    await tester.tapAt(plus);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tapAt(plus);
    await tester.pump();
    expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);
    expect(on(), isEmpty);
    expect(pageTaps, 0);

    final row = find.semantics.byLabel('Lantern 1');
    tester.semantics.tap(row);
    await tester.pump();
    expect(on(), ['tool-1']);

    // One that begins just in time and is held for longer.
    await tester.pump(const Duration(milliseconds: 50));
    final held = await tester.startGesture(plus);
    await tester.pump(const Duration(milliseconds: 100));
    await held.up();
    await tester.pump();
    expect(on(), ['tool-1']);
    expect(pageTaps, 0);

    await tester.tapAt(plus);
    await tester.pump();
    expect(on(), ['tool-1', 'tool-2']);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });

  for (final direct in [true, false]) {
    testWidgets('an MCP server that is away is ${direct ? 'asked again as the menu '
          'opens, not as it closes' : 'not asked from a chat of another kind'}',
        (tester) async {
      final registry = DirectModelRegistry();
      final model = registry.replaceProfileModels(
        DirectConnectionProfile.applePrivateCloudCompute(),
        [DirectRemoteModel(id: kApplePccRemoteModelId)],
      ).single;
      var asked = 0;
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(_FixedDiscoveryController.new),
          selectedModelProvider.overrideWithValue(
            direct ? model : const Model(id: 'kettle', name: 'Kettle'),
          ),
          apiServiceProvider.overrideWithValue(null),
          toolsListProvider.overrideWith(_NoTools.new),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
          secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
          directMcpSessionBuilderProvider.overrideWithValue((_) async {
            asked++;
            throw const SocketException('gone');
          }),
        ],
      );
      addTearDown(container.dispose);
      await container.read(directMcpServersProvider.notifier).upsert(
        DirectMcpServer(
          id: 'lantern',
          name: 'Lantern',
          endpoint: 'https://lantern.example/mcp',
        ),
      );
      // A Direct chat has read the list before.
      container.listen(directMcpToolsProvider, (_, _) {});
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ModernChatInput(onSendMessage: (_) {}),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(asked, 1);

      final button = find.byKey(const ValueKey('composer-overflow-button'));
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);
      expect(asked, direct ? 2 : 1);

      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(ComposerAttachmentKeyboard), findsNothing);
      expect(asked, direct ? 2 : 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    });
  }

  testWidgets("the menu says why an MCP server that was on is off, and a press has it "
      'on again', (tester) async {
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(
      DirectConnectionProfile.applePrivateCloudCompute(),
      [DirectRemoteModel(id: kApplePccRemoteModelId)],
    ).single;
    final container = ProviderContainer(
      overrides: [
        directModelRegistryProvider.overrideWithValue(registry),
        selectedModelProvider.overrideWithValue(model),
        selectedDirectWebSearchModeProvider.overrideWithValue(
          DirectWebSearchMode.providerHosted,
        ),
        webSearchAvailableProvider.overrideWithValue(true),
        imageGenerationAvailableProvider.overrideWithValue(false),
        directMcpToolsProvider.overrideWith(
          (ref) => const [Tool(id: 'local_mcp:lantern', name: 'Lantern')],
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(selectedToolIdsProvider.notifier).set(['local_mcp:lantern']);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: ComposerAttachmentKeyboard()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    final why = find.text('Off while Web Search is on');
    bool on(String title) => tester
        .widget<ToggleTile>(find.widgetWithText(ToggleTile, title))
        .selected;

    expect((on('Web Search'), on('Lantern')), (false, true));
    await tester.tap(find.text('Web Search'));
    await tester.pump();
    expect((on('Web Search'), on('Lantern')), (true, false));
    expect(why, findsOneWidget);
    await tester.tap(find.text('Lantern'));
    await tester.pump();
    expect((on('Web Search'), on('Lantern')), (false, true));
    expect(why, findsNothing);
  });
}

final class _FixedDiscoveryController extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

class _NoTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}
