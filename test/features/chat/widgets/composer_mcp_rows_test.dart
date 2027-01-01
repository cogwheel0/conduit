import 'package:conduit/features/chat/services/ios_keyboard_attachment_bridge.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_items.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final l10n = AppLocalizationsEn();

  for (final (mark, line) in [
    ('unreachable', "The server couldn't be reached."),
    ('unlisted', 'Could not list tools from this MCP server.'),
  ]) {
    testWidgets('an MCP server that is $mark says so in both menus, '
        'and can be switched off', (tester) async {
      final tool = Tool(
        id: 'local_mcp:lantern',
        name: 'Lantern',
        meta: {'source': 'local_mcp', mark: true},
      );
      final row = buildIosKeyboardAttachmentActions(
        l10n: l10n,
        attachmentAvailability: const ComposerOverflowAttachmentAvailability(),
        hermesMode: false,
        directMode: true,
        webSearchAvailable: false,
        webSearchEnabled: false,
        imageGenerationAvailable: false,
        imageGenerationEnabled: false,
        availableTools: [tool],
        selectedToolIds: [tool.id],
        availableFilters: const [],
        selectedFilterIds: const [],
        toolSettingsAvailable: false,
        compareModelsAvailable: false,
      ).single;
      expect(
        (row.label, row.subtitle, row.selected, row.enabled),
        ('Lantern', line, true, true),
      );

      final registry = DirectModelRegistry();
      final model = registry.replaceProfileModels(
        DirectConnectionProfile.applePrivateCloudCompute(),
        [DirectRemoteModel(id: kApplePccRemoteModelId)],
      ).single;
      final container = ProviderContainer(
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          selectedModelProvider.overrideWithValue(model),
          directMcpToolsProvider.overrideWith((ref) => [tool]),
        ],
      );
      addTearDown(container.dispose);
      container.read(selectedToolIdsProvider.notifier).set([tool.id]);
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
      expect(find.text(line), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Lantern'));
      expect(container.read(selectedToolIdsProvider), isEmpty);
    });
  }
}
