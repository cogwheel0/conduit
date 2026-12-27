import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a toggle row is activatable by screen readers', (tester) async {
    var toggles = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        home: Scaffold(
          body: Builder(
            builder: (context) => ToggleTile(
              glyph: const Icon(Icons.search),
              title: 'Web Search',
              subtitle: 'Search the web',
              selected: false,
              onToggle: () => toggles++,
              theme: context.conduitTheme,
            ),
          ),
        ),
      ),
    );

    // The labelled node replaces the InkWell's, so it must carry the tap.
    tester.semantics.tap(find.semantics.byLabel('Web Search'));
    expect(toggles, 1);
  });

  testWidgets('a quick pill says whether it is on', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pumpPills(tester);

    for (final name in ['Web', 'Image Gen', 'Tides', 'Seed Box']) {
      final pill = find.semantics.byLabel(name);
      Matcher says({required bool on}) => isSemantics(
        label: name,
        isButton: true,
        isEnabled: true,
        hasToggledState: true,
        isToggled: on,
        hasSelectedState: false,
        hasTapAction: true,
      );
      expect(pill, says(on: false), reason: name);
      tester.semantics.tap(pill);
      await tester.pump();
      expect(pill, says(on: true), reason: name);
      tester.semantics.tap(pill);
      await tester.pump();
      expect(pill, says(on: false), reason: name);
    }
    semantics.dispose();
  });

  // It stays chosen, as its row in the + panel says, and gives the reason.
  testWidgets('a chosen code interpreter that cannot run is still on', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _pumpPills(tester, block: CodeInterpreterBlock.unsupportedEngine);

    expect(
      find.semantics.byLabel('Code Interpreter'),
      isSemantics(
        hasToggledState: true,
        isToggled: true,
        hint: lookupAppLocalizations(const Locale('en'))
            .codeInterpreterBrowserEngine,
      ),
    );
    semantics.dispose();
  });
}

Future<void> _pumpPills(
  WidgetTester tester, {
  CodeInterpreterBlock? block,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWith(_PillSettings.new),
        selectedModelProvider.overrideWith(_FilteredModel.new),
        toolsListProvider.overrideWith(_OneTool.new),
        webSearchAvailableProvider.overrideWithValue(true),
        imageGenerationAvailableProvider.overrideWithValue(true),
        codeInterpreterOfferProvider.overrideWithValue(
          block == null ? null : (selected: true, block: block),
        ),
      ],
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

final class _PillSettings extends AppSettingsNotifier {
  @override
  AppSettings build() =>
      const AppSettings(quickPills: ['web', 'image', 'filter:tides', 'seeds']);
}

final class _FilteredModel extends SelectedModel {
  @override
  Model build() => const Model(
    id: 'server-model',
    name: 'Server Model',
    filters: [ToggleFilter(id: 'tides', name: 'Tides')],
  );
}

final class _OneTool extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [
    Tool(id: 'seeds', name: 'Seed Box'),
  ];
}
