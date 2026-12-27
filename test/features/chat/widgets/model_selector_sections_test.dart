import 'package:conduit/features/chat/widgets/model_selector_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/model_list_tile.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/temporary_folder.dart';

class _NoActive extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _FixedPersonalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _EmptySelected extends SelectedModel {
  @override
  Model? build() => null;
}

class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

/// The section titles in the more-models list fold their section away, and
/// a screen reader or a keyboard can do that as well as a tap.
void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    // Model rows draw an avatar through a cache that asks for a temp folder.
    useTemporaryFolder();
  });
  tearDown(() => db.close());

  Future<void> openMoreModels(
    WidgetTester tester, {
    List<Model>? models,
    List<String> pinned = const [],
    String shown = 'bravo-two',
  }) async {
    // The first four models are featured; the rest of the second endpoint
    // lands in its own section under more models.
    models ??= libreChatCatalog(
      startupConfig: const <String, dynamic>{},
      endpoints: const <String, dynamic>{
        'Alpha': <String, dynamic>{'order': 0},
        'Bravo': <String, dynamic>{'order': 1},
      },
      models: const <String, List<String>>{
        'Alpha': <String>['alpha-one', 'alpha-two', 'alpha-three'],
        'Bravo': <String>['bravo-one', 'bravo-two', 'bravo-three'],
      },
    );
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWith(_EmptySelected.new),
        activeConversationProvider.overrideWith(_NoActive.new),
        personalizationSettingsProvider.overrideWith(_FixedPersonalization.new),
        directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        effectivePinnedModelIdsProvider.overrideWithValue(pinned),
      ],
    );
    addTearDown(container.dispose);
    // Tall enough for the whole picker, with more models in view.
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModelSelectorSheet(models: models)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('More Models'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(shown), findsOneWidget);
  }

  testWidgets('a screen reader hears a section title as one button it can '
      'press', (tester) async {
    final semantics = tester.ensureSemantics();
    await openMoreModels(tester);

    final title = find.bySemanticsLabel('Bravo');
    expect(
      tester.getSemantics(title),
      isSemantics(
        label: 'Bravo',
        isButton: true,
        hasExpandedState: true,
        isExpanded: true,
        isFocusable: true,
        hasTapAction: true,
      ),
    );

    tester.semantics.tap(find.semantics.byLabel('Bravo'));
    await tester.pump();
    expect(find.text('bravo-two'), findsNothing);
    expect(
      tester.getSemantics(title),
      isSemantics(hasExpandedState: true, isExpanded: false),
    );
    semantics.dispose();
  });

  Finder row(String name) => find.descendant(
    of: find.byType(ModelListTile),
    matching: find.text(name),
  );

  Future<void> search(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(EditableText), query);
    await tester.pump();
  }

  testWidgets('without sections, its search finds a pinned model too', (
    tester,
  ) async {
    await openMoreModels(
      tester,
      models: const [
        Model(id: 'heron', name: 'Heron'),
        Model(id: 'resume-writer', name: 'Résumé Writer'),
        Model(id: 'tide-tables', name: 'Tide Tables'),
      ],
      pinned: const ['resume-writer'],
      shown: 'Heron',
    );
    expect(row('Résumé Writer'), findsNothing);

    await search(tester, 'resume w');
    expect(row('Résumé Writer'), findsOneWidget);
    expect(row('Heron'), findsNothing);
    expect(find.text('No results'), findsNothing);

    await search(tester, 'gull');
    expect(find.text('No results'), findsOneWidget);

    await search(tester, '');
    expect(row('Résumé Writer'), findsNothing);
    expect(row('Heron'), findsOneWidget);
  });

  testWidgets('its search finds the models of the first list too', (
    tester,
  ) async {
    await openMoreModels(tester);
    expect(row('alpha-two'), findsNothing);

    // One of the first list, whose whole section is there.
    await search(tester, 'alpha-two');
    expect(row('alpha-two'), findsOneWidget);
    expect(find.text('No results'), findsNothing);

    // A section's name finds all of it, each model once.
    await search(tester, 'bravo');
    for (final id in ['bravo-one', 'bravo-two', 'bravo-three']) {
      expect(row(id), findsOneWidget);
    }
    expect(row('alpha-one'), findsNothing);

    await search(tester, 'gamma');
    expect(find.text('No results'), findsOneWidget);

    // Without a search the list is as it was.
    await search(tester, '');
    expect(row('alpha-two'), findsNothing);
    expect(row('bravo-one'), findsNothing);
    expect(row('bravo-two'), findsOneWidget);
  });

  testWidgets('a keyboard folds and opens a section', (tester) async {
    await openMoreModels(tester);

    Focus.of(tester.element(find.text('Bravo'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(find.text('bravo-two'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(find.text('bravo-two'), findsOneWidget);
  });
}
