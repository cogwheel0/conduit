import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _NoTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

const _shed = 'https://shed.example.test';

void main() {
  for (final removed in [false, true]) {
    testWidgets('the + menu offers a terminal of the account\'s own '
        '${removed ? 'nowhere its server takes none' : 'where it can be used'}', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            directModelRegistryProvider.overrideWithValue(DirectModelRegistry()),
            selectedModelProvider.overrideWithValue(
              const Model(id: 'tide', name: 'Tide'),
            ),
            apiServiceProvider.overrideWithValue(null),
            toolsListProvider.overrideWith(_NoTools.new),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
            ownConnectionsRemovedProvider.overrideWithValue(removed),
            terminalAvailableServersProvider.overrideWith(
              (ref) async => [
                for (final (id, name, kind) in const [
                  ('loom', 'Loom room', TerminalServerKind.system),
                  (_shed, 'Own shed', TerminalServerKind.direct),
                ])
                  TerminalServerInfo(
                    kind: kind,
                    selectionId: id,
                    name: name,
                    baseUrl: Uri.parse('https://terminals.example.test'),
                  ),
              ],
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: ComposerAttachmentKeyboard()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Loom room'), findsOneWidget);
      expect(find.text('Own shed'), removed ? findsNothing : findsOneWidget);
    });
  }
}
