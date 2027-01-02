import 'package:conduit/features/chat/widgets/model_selector_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/touch_exploration.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/modal_safe_area.dart';
import 'package:conduit/shared/widgets/model_list_tile.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/screen_reader_stops.dart';
import '../../../support/temporary_folder.dart';

class _NoActive extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _FixedPersonalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

/// Couldn't be read, the first time.
class _FailedOnce extends PersonalizationSettings {
  static int reads = 0;

  @override
  Future<ServerUserSettings> build() async =>
      reads++ == 0 ? throw StateError('away') : const ServerUserSettings();
}

class _Pinning extends _FixedPersonalization {
  _Pinning(this.asked);

  final List<String> asked;

  @override
  Future<ServerUserSettings> togglePinnedModel(String modelId) async {
    asked.add(modelId);
    return const ServerUserSettings();
  }
}

class _FixedSelected extends SelectedModel {
  _FixedSelected(this._model);
  final Model? _model;

  @override
  Model? build() => _model;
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

  Future<void> pumpSheet(
    WidgetTester tester,
    List<Model> models, {
    Model? selected,
    List<String> pinned = const [],
    bool canPin = true,
    PersonalizationSettings Function() settings = _FixedPersonalization.new,
    Future<void> Function(ProviderContainer container)? before,
    Size size = const Size(1200, 2400),
  }) async {
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWith(() => _FixedSelected(selected)),
        activeConversationProvider.overrideWith(_NoActive.new),
        personalizationSettingsProvider.overrideWith(settings),
        directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        effectivePinnedModelIdsProvider.overrideWithValue(pinned),
        canTogglePinnedModelsProvider.overrideWithValue(canPin),
      ],
    );
    addTearDown(container.dispose);
    await before?.call(container);
    // Tall enough for the whole picker, with more models in view.
    tester.view.physicalSize = size;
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
  }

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
    await pumpSheet(tester, models, pinned: pinned);
    await tester.tap(find.text('More Models'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(shown), findsOneWidget);
  }

  for (final size in const [Size(402, 874), Size(667, 375)]) {
    testWidgets(
      'at a large text size more models are reached in ${size.width} x '
      '${size.height}, also with the sheet at its lowest',
      (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 3.1;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await pumpSheet(tester, [
          for (var i = 0; i < 20; i++) Model(id: 'm$i', name: 'Model $i'),
        ], size: size);
        Future<void> drag(Offset from, double dy) async {
          await tester.dragFrom(from, Offset(0, dy));
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
          expect(tester.takeException(), isNull);
        }

        Future<void> reach(Finder finder) async {
          for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
            final sheet = tester.getRect(find.byType(ModalSheetSafeArea));
            await drag(sheet.bottomCenter - const Offset(0, 40), -60);
          }
          expect(finder, findsOneWidget);
        }

        final more = find.text('More Models').hitTestable();
        await reach(more);
        await tester.tap(more);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        for (var i = 0; i < 8; i++) {
          final sheet = tester.getRect(find.byType(ModalSheetSafeArea));
          await drag(sheet.bottomCenter - const Offset(0, 100), 90);
        }
        expect(
          tester.getSize(find.byType(ModalSheetSafeArea)).height,
          lessThan(0.6 * size.height),
        );
        await reach(find.text('Model 19').hitTestable());
      },
    );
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

  testWidgets('a screen reader hears the page\'s title as a heading and each '
      'model as a button, and its next page brings the next models', (tester) async {
    touchExploration.value = true;
    addTearDown(() => touchExploration.value = null);
    final semantics = tester.ensureSemantics();
    final models = [
      for (var i = 0; i < 60; i++)
        Model(
          id: 'm$i',
          name: 'Wren $i',
          isMultimodal: true,
          metadata: const {
            'tags': ['Kit Direct'],
          },
        ),
    ];
    await openMoreModels(tester, models: models, shown: 'Wren 5');

    final words = [
      for (final stop in screenReaderStops(tester))
        if (stop.label.isNotEmpty) stop,
    ];
    final title = words.firstWhere((stop) => stop.label == 'More Models');
    expect(title.flagsCollection.isHeader, isTrue);
    final at = words.indexWhere((stop) => stop.label.contains('Wren 5'));
    final row = words[at];
    expect(row.label, startsWith('Wren 5'));
    expect(row.label, endsWith('Kit Direct, Multimodal'));
    expect(words[at + 1].label, startsWith('Wren 6'));
    expect(row.flagsCollection.isButton, isTrue);
    expect(await screenReaderNextPage(tester), greaterThan(0));
    semantics.dispose();
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('a screen reader hears that a model is pinned, and pins one from '
        'the actions of its row', (tester) async {
      final semantics = tester.ensureSemantics();
      final asked = <String>[];
      await pumpSheet(
        tester,
        const [
          Model(id: 'wren', name: 'Wren'),
          Model(id: 'kite', name: 'Kite'),
        ],
        // Else it is among More Models.
        selected: const Model(id: 'kite', name: 'Kite'),
        pinned: ['wren'],
        settings: () => _Pinning(asked),
      );
      SemanticsData row(String name) => screenReaderStops(tester)
          .singleWhere((stop) => stop.label.startsWith(name));
      List<String?> actions(String name) => [
        for (final id in row(name).customSemanticsActionIds ?? const <int>[])
          CustomSemanticsAction.getAction(id)?.label,
      ];
      expect(row('Wren').label, endsWith('Pinned'));
      expect(row('Kite').label, isNot(contains('Pinned')));
      expect(actions('Wren'), ['Unpin']);
      expect(actions('Kite'), ['Pin']);

      tester.semantics.customAction(
        find.semantics.byLabel(RegExp('^Kite')),
        const CustomSemanticsAction(label: 'Pin'),
      );
      await tester.pump();
      expect(asked, ['kite']);
      semantics.dispose();
    }, variant: TargetPlatformVariant.only(platform));

    testWidgets('a screen reader meets no button without words in the search for '
        'models, and hears that nothing was found', (tester) async {
      final semantics = tester.ensureSemantics();
      await openMoreModels(tester);
      await tester.enterText(find.byType(EditableText), 'heron');
      await tester.pump(const Duration(milliseconds: 400));
      final stops = screenReaderStops(tester);
      expect([
        for (final stop in stops)
          if (stop.flagsCollection.isButton &&
              stop.label.isEmpty &&
              stop.tooltip.isEmpty)
            stop,
      ], isEmpty);
      final none = stops.singleWhere((stop) => stop.label == 'No results');
      expect(none.flagsCollection.isLiveRegion, isTrue);
      semantics.dispose();
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets("opened after the account's settings couldn't be read, it asks "
      'for them again', (tester) async {
    _FailedOnce.reads = 0;
    late ProviderContainer app;
    await pumpSheet(
      tester,
      [const Model(id: 'kestrel', name: 'Kestrel')],
      settings: _FailedOnce.new,
      before: (container) async {
        app = container;
        container.listen(personalizationSettingsProvider, (_, _) {});
        await tester.pump();
        expect(container.read(personalizationSettingsProvider).hasError, true);
      },
    );
    expect(app.read(personalizationSettingsProvider).hasValue, true);
    expect(_FailedOnce.reads, 2);
  });

  testWidgets('a screen reader hears which model is chosen, and whether Fast '
      'Tier is on', (tester) async {
    final semantics = tester.ensureSemantics();
    Model hermes(String name) => hermesDesktopModel(
      modelId: name,
      name: name,
      provider: 'harbor',
      supportsFast: true,
    );
    final chosen = hermes('tide-large');
    await pumpSheet(tester, [chosen, hermes('tide-small')], selected: chosen);

    Finder row(String name) => find.ancestor(
      of: find.text(name),
      matching: find.byType(ModelListTile),
    );
    expect(
      tester.getSemantics(row('tide-large')),
      isSemantics(isSelected: true, hasTapAction: true),
    );
    expect(
      tester.getSemantics(row('tide-small')),
      isSemantics(isSelected: false, hasTapAction: true),
    );

    // Its name alone: the state is the platform's to say.
    final fast = find.semantics.byLabel('Fast Tier');
    for (final on in [false, true]) {
      expect(
        fast,
        isSemantics(
          label: 'Fast Tier',
          hasToggledState: true,
          isToggled: on,
          hasTapAction: true,
        ),
      );
      tester.semantics.tap(fast);
      await tester.pump();
    }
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
