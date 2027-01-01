import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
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
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ModernChatInput(onSendMessage: (_) {}),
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
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tapAt(plus);
    await tester.pump();
    expect(find.byType(ComposerAttachmentKeyboard), findsOneWidget);
    expect(on(), isEmpty);

    final row = find.semantics.byLabel('Lantern 1');
    tester.semantics.tap(row);
    await tester.pump();
    expect(on(), ['tool-1']);

    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(plus);
    await tester.pump();
    expect(on(), ['tool-1', 'tool-2']);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

final class _FixedDiscoveryController extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}
