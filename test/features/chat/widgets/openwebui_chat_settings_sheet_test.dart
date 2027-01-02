import 'dart:async';
import 'dart:convert';

import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/features/chat/widgets/openwebui_chat_settings_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show
        LocalReasoningEfforts,
        localReasoningEffortForModel,
        localReasoningEffortsProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/native_platform_views.dart';

final _en = AppLocalizationsEn();

class _SeededActive extends ActiveConversationNotifier {
  _SeededActive(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _SwitchableModel extends SelectedModel {
  _SwitchableModel(this.initial);

  final Model initial;

  @override
  Model? build() => initial;

  void select(Model model) => state = model;
}

/// The picker's per-model picks, kept in memory so no test inherits picks an
/// earlier file saved to the shared preference store.
class _MemoryEfforts extends LocalReasoningEfforts {
  _MemoryEfforts([this.initial = const {}]);

  final Map<String, String> initial;

  @override
  Map<String, String> build() => initial;

  @override
  Future<void> set(String key, String? effort) async {
    final updated = Map<String, String>.of(state)..remove(key);
    state = {...updated, key: ?effort};
  }
}

class _Offered extends Models {
  _Offered(this.models);

  final List<Model> models;

  @override
  Future<List<Model>> build() => SynchronousFuture(models);
}

class _NoDrainEngine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

class _Settings extends AppSettingsNotifier {
  _Settings({required this.advanced});

  final bool advanced;
  final turnedOn = <bool>[];

  @override
  AppSettings build() => AppSettings(advancedFeaturesEnabled: advanced);

  @override
  Future<void> setAdvancedFeaturesEnabled(bool value) async {
    turnedOn.add(value);
    state = state.copyWith(advancedFeaturesEnabled: value);
  }
}

ApiService _api(String id) => ApiService(
  serverConfig: ServerConfig(id: id, name: id, url: 'https://$id.example.test'),
  workerManager: WorkerManager(),
);

const _phone = Size(390, 844);
const _keyboardHeight = 336.0;

const _model = Model(id: 'gpt-5', name: 'GPT-5');
const _plainModel = Model(id: 'plain-chat-model', name: 'Plain');

Conversation _conversation(
  String id, {
  Map<String, dynamic>? chatParams,
  String? model,
}) =>
    withChatStorageProvenance(
      Conversation(
        id: id,
        title: 'Chat',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
        model: model,
        chatParams: chatParams ?? const {},
      ),
      ChatStorageKind.openWebUi,
    );

void main() {
  late AppDatabase db;
  late _Settings settings;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> activateButton(WidgetTester tester, Finder target) async {
    final nativeView = find.descendant(
      of: target,
      matching: find.byType(UiKitView),
    );
    if (nativeView.evaluate().isEmpty) {
      await tester.tap(target);
    } else {
      // The fake platform-view host cannot synthesize UIKit's pressed event.
      final button = find.descendant(
        of: target,
        matching: find.byType(CNButton),
      );
      tester.widget<CNButton>(button).onPressed!();
    }
  }

  Future<void> seed(String id, Map<String, dynamic> params) => db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: id,
          title: 'Chat',
          createdAt: 1,
          updatedAt: 1,
          bodySynced: const Value(true),
          rawExtra: Value(
            jsonEncode(<String, dynamic>{
              'params': params,
              'tags': <String>['keep'],
            }),
          ),
        ),
      );

  Future<Map<String, dynamic>?> stored(
    WidgetTester tester,
    String id, {
    AppDatabase? database,
  }) async => await tester.runAsync<Map<String, dynamic>?>(
    () => (database ?? db).chatsDao.getChatParams(id),
  );

  /// The other server's own database, holding its own chat [id].
  Future<AppDatabase> otherServerDatabase(
    WidgetTester tester,
    String id,
    Map<String, dynamic> params,
  ) async {
    final other = AppDatabase(NativeDatabase.memory());
    addTearDown(() => tester.runAsync(other.close));
    await tester.runAsync(
      () => other
          .into(other.chats)
          .insert(
            ChatsCompanion.insert(
              id: id,
              title: 'Chat',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
              rawExtra: Value(jsonEncode(<String, dynamic>{'params': params})),
            ),
          ),
    );
    return other;
  }

  /// Real database work completes outside the test's fake clock.
  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pumpAndSettle();
  }

  Future<ProviderContainer> openSheet(
    WidgetTester tester, {
    Conversation? active,
    OpenWebUiChatSettingsAccess access = OpenWebUiChatSettingsAccess.all,
    Model model = _model,
    List<Model>? offered,
    _SwitchableModel? selection,
    Map<String, String> picks = const {},
    bool advanced = true,
    bool native = false,
    Future<void> Function()? accessGate,
  }) async {
    if (native) {
      // The presenter iOS 26 devices use: CNBottomSheet supplies Flutter's
      // own Material, not the material_ui one these controls look up.
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      tester.view.physicalSize = _phone;
      tester.view.padding = const FakeViewPadding(top: 62, bottom: 34);
      tester.view.viewPadding = const FakeViewPadding(top: 62, bottom: 34);
    } else {
      // Tall enough that the lazy list builds every field, so a test does not
      // depend on where the list happens to be scrolled.
      tester.view.physicalSize = const Size(800, 4000);
    }
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    settings = _Settings(advanced: advanced);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(_api('sheet')),
        reviewerModeProvider.overrideWithValue(false),
        if (offered != null)
          modelsProvider.overrideWith(() => _Offered(offered)),
        if (selection != null)
          selectedModelProvider.overrideWith(() => selection)
        else
          selectedModelProvider.overrideWithValue(model),
        activeConversationProvider.overrideWith(() => _SeededActive(active)),
        localReasoningEffortsProvider.overrideWith(() => _MemoryEfforts(picks)),
        syncEngineProvider.overrideWith(_NoDrainEngine.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        openWebUiChatSettingsAccessProvider.overrideWith((ref) async {
          await accessGate?.call();
          return access;
        }),
        appSettingsProvider.overrideWith(() => settings),
      ],
    );
    addTearDown(container.dispose);
    // The app resolves permissions long before the menu can be opened.
    container.listen(openWebUiChatSettingsAccessProvider, (_, _) {});
    await container.read(openWebUiChatSettingsAccessProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => LegacyDesignCompatibility(child: child!),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: TextButton(
                  onPressed: () => showOpenWebUiChatSettings(context, ref),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return container;
  }

  Finder field(String key) => find.byKey(ValueKey('chat-setting-$key'));
  Finder saveButton() => find.byKey(const ValueKey('chat-settings-save'));
  Finder closeButton() => find.byKey(const ValueKey('chat-settings-close'));
  Finder discardButton() => find.text(_en.workspaceEditorDiscardConfirm);
  Finder keepEditingButton() => find.text(_en.workspaceEditorKeepEditing);

  String fieldText(WidgetTester tester, String key) => tester
      .widget<TextField>(
        find.descendant(of: field(key), matching: find.byType(TextField)),
      )
      .controller!
      .text;

  Future<void> typeInto(WidgetTester tester, Finder finder, String text) async {
    await tester.enterText(
      find.descendant(of: finder, matching: find.byType(EditableText)),
      text,
    );
    await tester.pump();
  }

  bool saveEnabled(WidgetTester tester) {
    final native = find.descendant(
      of: saveButton(),
      matching: find.byType(CNButton),
    );
    if (native.evaluate().isNotEmpty) {
      return tester.widget<CNButton>(native).onPressed != null;
    }
    final button = tester.widget<ElevatedButton>(
      find.descendant(
        of: saveButton(),
        matching: find.byWidgetPredicate((w) => w is ElevatedButton),
      ),
    );
    return button.onPressed != null;
  }

  /// The software keyboard, as the engine reports it: it covers the bottom of
  /// the view and takes the home-indicator inset with it.
  void keyboard(WidgetTester tester, {required bool up}) {
    tester.view.viewInsets = FakeViewPadding(bottom: up ? _keyboardHeight : 0);
    tester.view.padding = FakeViewPadding(top: 62, bottom: up ? 0 : 34);
  }

  /// Scrolls the sheet's own list until [target] is on screen, above the
  /// keyboard when it is up.
  Future<void> reveal(WidgetTester tester, Finder target) async {
    await tester.scrollUntilVisible(
      target,
      120,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    final keyboardTop =
        tester.view.physicalSize.height - tester.view.viewInsets.bottom;
    expect(tester.getBottomLeft(target).dy, lessThanOrEqualTo(keyboardTop));
  }

  group('editing a stored chat', () {
    testWidgets('changing one setting saves exactly that one', (tester) async {
      await tester.runAsync(
        () => seed('c1', {
          'temperature': 0.2,
          'top_p': 0.9,
          'system': 'Keep me',
          'custom_params': {'k': 1},
        }),
      );
      final c = await openSheet(
        tester,
        active: _conversation(
          'c1',
          chatParams: {
            'temperature': 0.2,
            'top_p': 0.9,
            'system': 'Keep me',
            'custom_params': {'k': 1},
          },
        ),
      );

      await typeInto(tester, field('temperature'), '0.8');
      await tester.tap(saveButton());
      await settle(tester);

      expect((await stored(tester, 'c1'))!['temperature'], 0.8);
      expect((await stored(tester, 'c1'))!['top_p'], 0.9);
      expect((await stored(tester, 'c1'))!['system'], 'Keep me');
      expect((await stored(tester, 'c1'))!['custom_params'], {'k': 1});
      expect(find.text(_en.chatSettingsTitle), findsNothing);
      expect(
        c.read(activeConversationProvider)!.chatParams['temperature'],
        0.8,
      );
      final ops = await tester.runAsync(
        () => db.outboxDao.pendingForChat('c1'),
      );
      expect(ops!.map((op) => op.kind), ['updateChat']);
    });

    testWidgets('reset restores inheritance and leaves hidden params alone', (
      tester,
    ) async {
      final params = {
        'temperature': 0.2,
        'top_p': 0.9,
        'num_gpu': 3,
        'custom_params': {'k': 1},
      };
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      await tester.tap(
        find.byKey(const ValueKey('chat-setting-reset-temperature')),
      );
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      final saved = (await stored(tester, 'c1'))!;
      expect(saved.containsKey('temperature'), isFalse);
      expect(saved['top_p'], 0.9);
      expect(saved['num_gpu'], 3);
      expect(saved['custom_params'], {'k': 1});
    });

    testWidgets('reset all removes what the editor knows and nothing else', (
      tester,
    ) async {
      final params = {
        'system': 'S',
        'temperature': 0.2,
        'seed': 4,
        'num_gpu': 3,
        'custom_params': {'k': 1},
      };
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      await tester.tap(find.byKey(const ValueKey('chat-settings-reset-all')));
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      expect(await stored(tester, 'c1'), {
        'num_gpu': 3,
        'custom_params': {'k': 1},
      });
    });

    testWidgets('an unreadable-to-the-editor value is kept, and noted', (
      tester,
    ) async {
      final params = {'temperature': 'hot', 'num_gpu': 3};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      expect(find.text(_en.chatSettingsOtherKept), findsOneWidget);
      // Opening and changing nothing is not even saveable.
      expect(saveEnabled(tester), isFalse);
    });

    testWidgets('closing without saving changes nothing', (tester) async {
      final params = {'temperature': 0.2};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      await typeInto(tester, field('temperature'), '1.5');
      await tester.tap(closeButton());
      await tester.pumpAndSettle();
      await tester.tap(discardButton());
      await settle(tester);

      expect(find.text(_en.chatSettingsTitle), findsNothing);
      expect(await stored(tester, 'c1'), {'temperature': 0.2});
      final ops = await tester.runAsync(
        () => db.outboxDao.pendingForChat('c1'),
      );
      expect(ops, isEmpty);
    });
  });

  group('validation', () {
    testWidgets('a bad number shows why and cannot be saved', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await typeInto(tester, field('temperature'), '3');

      expect(find.text(_en.chatSettingErrorRange('0', '2')), findsOneWidget);
      expect(saveEnabled(tester), isFalse);

      await typeInto(tester, field('seed'), '1.5');
      expect(find.text(_en.chatSettingErrorNotAWholeNumber), findsOneWidget);

      await typeInto(tester, field('max_tokens'), '0');
      expect(find.text(_en.chatSettingErrorMinimum('1')), findsOneWidget);

      await typeInto(tester, field('temperature'), '1');
      await typeInto(tester, field('seed'), '5');
      await typeInto(tester, field('max_tokens'), '10');
      expect(saveEnabled(tester), isTrue);
      expect(await stored(tester, 'c1'), isEmpty);
    });
  });

  group('system prompt', () {
    testWidgets(
      'an empty custom prompt is saved as an explicit empty override',
      (tester) async {
        await tester.runAsync(() => seed('c1', {}));
        await openSheet(tester, active: _conversation('c1'));

        await tester.tap(
          find.byKey(const ValueKey('chat-settings-system-custom')),
        );
        await tester.pump();
        // The consequence is spelled out before anything is saved.
        expect(
          find.byKey(const ValueKey('chat-settings-system-empty-note')),
          findsOneWidget,
        );
        expect(
          find.text(_en.chatSettingsSystemPromptEmptyNote),
          findsOneWidget,
        );
        await tester.tap(saveButton());
        await settle(tester);

        final saved = (await stored(tester, 'c1'))!;
        expect(saved.containsKey('system'), isTrue);
        expect(saved['system'], '');
      },
    );

    testWidgets('Inherit removes the override instead of saving an empty one', (
      tester,
    ) async {
      final params = {'system': 'Be brief.'};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      await tester.tap(
        find.byKey(const ValueKey('chat-settings-system-inherit')),
      );
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      expect((await stored(tester, 'c1'))!.containsKey('system'), isFalse);
    });

    testWidgets('typing a prompt saves it', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await tester.tap(
        find.byKey(const ValueKey('chat-settings-system-custom')),
      );
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('chat-settings-system-field')),
          matching: find.byType(TextField),
        ),
        'Answer in French.',
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('chat-settings-system-empty-note')),
        findsNothing,
      );
      await tester.tap(saveButton());
      await settle(tester);

      expect((await stored(tester, 'c1'))!['system'], 'Answer in French.');
    });
  });

  group('choices', () {
    testWidgets('reasoning effort and tool calling save their picks', (
      tester,
    ) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await tester.ensureVisible(
        find.byKey(const ValueKey('chat-setting-reasoning_effort-high')),
      );
      await tester.tap(
        find.byKey(const ValueKey('chat-setting-reasoning_effort-high')),
      );
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(const ValueKey('chat-setting-function_calling-native')),
      );
      await tester.tap(
        find.byKey(const ValueKey('chat-setting-function_calling-native')),
      );
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      final saved = (await stored(tester, 'c1'))!;
      expect(saved['reasoning_effort'], 'high');
      expect(saved['function_calling'], 'native');
    });

    testWidgets('an undeclared model still offers the effort control', (
      tester,
    ) async {
      // Issue #779: the picker is offered for every model that does not
      // explicitly refuse the parameter.
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'), model: _plainModel);

      expect(
        find.byKey(const ValueKey('chat-setting-reasoning_effort-high')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('chat-setting-function_calling-native')),
        findsOneWidget,
      );
    });

    // The default stands in for it on screen, and other chats run on that.
    testWidgets('a saved effort of a chat whose model is gone is no pick of '
        'the model shown in its place', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      final container = await openSheet(
        tester,
        active: _conversation('c1', model: 'gone-model'),
        offered: const [_model],
      );
      final high = find.byKey(
        const ValueKey('chat-setting-reasoning_effort-high'),
      );
      await tester.ensureVisible(high);
      await tester.tap(high);
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      expect((await stored(tester, 'c1'))!['reasoning_effort'], 'high');
      expect(localReasoningEffortForModel(container.read, _model), isNull);
    });

    testWidgets('a saved effort is the own pick of the model it was made for', (
      tester,
    ) async {
      // A model that does not advertise reasoning effort is sent only its own
      // pick (issue #611), so an effort saved here must count as that pick,
      // for the model the sheet opened with.
      await tester.runAsync(() => seed('c1', {}));
      final selection = _SwitchableModel(_plainModel);
      final container = await openSheet(
        tester,
        active: _conversation('c1'),
        selection: selection,
      );

      await tester.ensureVisible(
        find.byKey(const ValueKey('chat-setting-reasoning_effort-high')),
      );
      await tester.tap(
        find.byKey(const ValueKey('chat-setting-reasoning_effort-high')),
      );
      await tester.pump();
      // Another model is picked while the sheet is still open.
      selection.select(_model);
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      expect((await stored(tester, 'c1'))!['reasoning_effort'], 'high');
      expect(localReasoningEffortForModel(container.read, _plainModel), 'high');
      expect(localReasoningEffortForModel(container.read, _model), isNull);
    });

    // The model's own pick follows the field: "Your default" removes it, so
    // the user's default applies again, and Automatic is recorded as such.
    for (final (chip, ownPick) in [
      ('inherit', null),
      ('default', 'automatic'),
    ]) {
      testWidgets('choosing $chip leaves the model\'s own pick at $ownPick', (
        tester,
      ) async {
        final params = {'reasoning_effort': 'high'};
        await tester.runAsync(() => seed('c1', params));
        final container = await openSheet(
          tester,
          active: _conversation('c1', chatParams: params),
          picks: const {'openwebui:sheet:gpt-5': 'high'},
        );

        final finder = find.byKey(
          ValueKey('chat-setting-reasoning_effort-$chip'),
        );
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pump();
        await tester.tap(saveButton());
        await settle(tester);

        final saved = (await stored(tester, 'c1'))!;
        expect(saved.containsKey('reasoning_effort'), chip == 'default');
        expect(localReasoningEffortForModel(container.read, _model), ownPick);
      });
    }

    testWidgets('a pick saved as the server changes stays off the new one', (
      tester,
    ) async {
      // The pick's key names the model on the server the sheet was opened
      // on; the same model id on the server switched to keeps its own pick.
      await tester.runAsync(() => seed('c1', {}));
      final other = await otherServerDatabase(tester, 'c1', {'seed': 100});
      final c = await openSheet(tester, active: _conversation('c1'));

      final high = find.byKey(
        const ValueKey('chat-setting-reasoning_effort-high'),
      );
      await tester.ensureVisible(high);
      await tester.tap(high);
      await tester.pump();
      // The chat write waits on the database, past the save's owner checks,
      // while the other server becomes active.
      final writeGate = Completer<void>();
      final holding = db.transaction(() => writeGate.future);
      await tester.tap(saveButton());
      await tester.pump();
      c.updateOverrides([
        appDatabaseProvider.overrideWithValue(other),
        apiServiceProvider.overrideWithValue(_api('another-server')),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(_model),
        activeConversationProvider.overrideWith(
          () => _SeededActive(_conversation('c1')),
        ),
        localReasoningEffortsProvider.overrideWith(() => _MemoryEfforts()),
        syncEngineProvider.overrideWith(_NoDrainEngine.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => OpenWebUiChatSettingsAccess.all,
        ),
        appSettingsProvider.overrideWith(() => settings),
      ]);
      expect(c.read(appDatabaseProvider), same(other));
      writeGate.complete();
      await tester.runAsync(() => holding);
      await settle(tester);

      expect((await stored(tester, 'c1'))!['reasoning_effort'], 'high');
      expect(await stored(tester, 'c1', database: other), {'seed': 100});
      expect(c.read(localReasoningEffortsProvider), isEmpty);
    });

    testWidgets('a model that refuses reasoning has no effort control', (
      tester,
    ) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(
        tester,
        active: _conversation('c1'),
        model: const Model(
          id: 'denied-chat-model',
          name: 'Denied',
          capabilities: <String, dynamic>{'reasoning_effort': false},
        ),
      );

      expect(
        find.byKey(const ValueKey('chat-setting-reasoning_effort-high')),
        findsNothing,
      );
    });

    testWidgets(
      'response format is not offered to a model that cannot use it',
      (tester) async {
        await tester.runAsync(() => seed('c1', {}));
        await openSheet(tester, active: _conversation('c1'));

        expect(field('format'), findsNothing);
      },
    );

    // Its list does not say that it is offered: the server is asked.
    testWidgets("a hidden model's own settings are offered in its chat", (
      tester,
    ) async {
      await openSheet(
        tester,
        active: _conversation('c1', model: 'hidden-ollama'),
        model: const Model(
          id: 'hidden-ollama',
          name: 'Hidden',
          metadata: {'owned_by': 'ollama'},
        ),
        offered: const [_model],
      );
      expect(field('format'), findsOneWidget);
    });

    testWidgets('response format is offered to an Ollama model and saved', (
      tester,
    ) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(
        tester,
        active: _conversation('c1'),
        model: const Model(
          id: 'llama',
          name: 'Llama',
          metadata: {'owned_by': 'ollama'},
        ),
      );

      expect(field('format'), findsOneWidget);
      await typeInto(tester, field('format'), '{"type":');
      expect(find.text(_en.chatSettingErrorNotJson), findsOneWidget);
      expect(saveEnabled(tester), isFalse);

      await typeInto(tester, field('format'), '{"type":"object"}');
      await tester.tap(saveButton());
      await settle(tester);

      expect((await stored(tester, 'c1'))!['format'], {'type': 'object'});
    });
  });

  group('on the native iOS 26 sheet', () {
    setUp(stubNativePlatformViews);
    testWidgets('edits, resets and saves from a phone with the keyboard up', (
      tester,
    ) async {
      final params = {
        'temperature': 0.2,
        'top_p': 0.9,
        'system': 'Keep me',
        'num_gpu': 3,
        'custom_params': {'k': 1},
      };
      await tester.runAsync(() => seed('c1', params));
      final c = await openSheet(
        tester,
        native: true,
        active: _conversation('c1', chatParams: params),
      );

      expect(find.text(_en.chatSettingsTitle), findsOneWidget);

      keyboard(tester, up: true);
      await tester.pumpAndSettle();
      await typeInto(
        tester,
        find.byKey(const ValueKey('chat-settings-system-field')),
        'Be brief',
      );
      await reveal(tester, field('temperature'));
      await typeInto(tester, field('temperature'), '0.8');
      await reveal(
        tester,
        find.byKey(const ValueKey('chat-setting-reset-top_p')),
      );
      await tester.tap(find.byKey(const ValueKey('chat-setting-reset-top_p')));
      await tester.pump();
      final nativeCalling = find.byKey(
        const ValueKey('chat-setting-function_calling-native'),
      );
      await reveal(tester, nativeCalling);
      await tester.tap(nativeCalling);
      await tester.pump();

      // With the keyboard up the form scrolls above it and both buttons stay
      // reachable.
      const keyboardTop = 844 - _keyboardHeight;
      expect(
        tester.getBottomLeft(saveButton()).dy,
        lessThanOrEqualTo(keyboardTop),
      );
      expect(tester.getTopLeft(closeButton()).dy, greaterThanOrEqualTo(0));
      expect(saveEnabled(tester), isTrue);

      tester.platformDispatcher.textScaleFactorTestValue = 3.1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(saveButton());
      await tester.pumpAndSettle();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      keyboard(tester, up: false);
      await tester.pumpAndSettle();
      await activateButton(tester, saveButton());
      await settle(tester);

      final saved = (await stored(tester, 'c1'))!;
      expect(saved['system'], 'Be brief');
      expect(saved['temperature'], 0.8);
      expect(saved.containsKey('top_p'), isFalse);
      expect(saved['function_calling'], 'native');
      expect(saved['num_gpu'], 3);
      expect(saved['custom_params'], {'k': 1});
      expect(find.text(_en.chatSettingsTitle), findsNothing);
      expect(
        c.read(activeConversationProvider)!.chatParams['temperature'],
        0.8,
      );
      final ops = await tester.runAsync(
        () => db.outboxDao.pendingForChat('c1'),
      );
      expect(ops!.map((op) => op.kind), ['updateChat']);
      await tester.pump(const Duration(milliseconds: 500));
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('Close without edits closes it and keeps what was saved', (
      tester,
    ) async {
      final params = {'temperature': 0.2};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(
        tester,
        native: true,
        active: _conversation('c1', chatParams: params),
      );

      // Typing a value and putting it back leaves nothing to discard.
      await typeInto(tester, field('temperature'), '1.5');
      await typeInto(tester, field('temperature'), '0.2');
      await activateButton(tester, closeButton());
      await settle(tester);

      expect(find.text(_en.chatSettingsTitle), findsNothing);
      expect(await stored(tester, 'c1'), {'temperature': 0.2});
      await tester.pump(const Duration(milliseconds: 500));
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  group('permissions', () {
    testWidgets('without parameter rights only the prompt can change', (
      tester,
    ) async {
      final params = {'seed': 1};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(
        tester,
        active: _conversation('c1', chatParams: params),
        access: const OpenWebUiChatSettingsAccess(
          canEditSystemPrompt: true,
          canEditParameters: false,
        ),
      );

      expect(
        find.byKey(const ValueKey('chat-settings-parameters-locked')),
        findsOneWidget,
      );
      expect(field('temperature'), findsNothing);
      expect(find.text(_en.chatSettingsParametersLocked), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('chat-settings-system-custom')),
      );
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('chat-settings-system-field')),
          matching: find.byType(TextField),
        ),
        'New prompt',
      );
      await tester.pump();
      await tester.tap(saveButton());
      await settle(tester);

      expect(await stored(tester, 'c1'), {'seed': 1, 'system': 'New prompt'});
    });

    testWidgets('without system-prompt rights the prompt is locked', (
      tester,
    ) async {
      final params = {'system': 'Locked prompt'};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(
        tester,
        active: _conversation('c1', chatParams: params),
        access: const OpenWebUiChatSettingsAccess(
          canEditSystemPrompt: false,
          canEditParameters: true,
        ),
      );

      expect(
        find.byKey(const ValueKey('chat-settings-system-locked')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('chat-settings-system-field')),
        findsNothing,
      );

      // Reset all must not reach into the half the account may not change.
      await tester.tap(find.byKey(const ValueKey('chat-settings-reset-all')));
      await tester.pump();
      await typeInto(tester, field('seed'), '9');
      await tester.tap(saveButton());
      await settle(tester);

      expect(await stored(tester, 'c1'), {
        'system': 'Locked prompt',
        'seed': 9,
      });
    });
  });

  group('when saving fails', () {
    testWidgets(
      'a server switch mid-edit keeps the sheet and the typed value',
      (tester) async {
        final params = {'temperature': 0.2};
        await tester.runAsync(() => seed('c1', params));
        final other = await otherServerDatabase(tester, 'c1', {'seed': 100});
        final c = await openSheet(
          tester,
          active: _conversation('c1', chatParams: params),
        );

        await typeInto(tester, field('temperature'), '0.9');
        c.updateOverrides([
          appDatabaseProvider.overrideWithValue(other),
          apiServiceProvider.overrideWithValue(_api('another-server')),
          reviewerModeProvider.overrideWithValue(false),
          selectedModelProvider.overrideWithValue(_model),
          activeConversationProvider.overrideWith(
            () => _SeededActive(_conversation('c1', chatParams: params)),
          ),
          localReasoningEffortsProvider.overrideWith(() => _MemoryEfforts()),
          syncEngineProvider.overrideWith(_NoDrainEngine.new),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'me',
              username: 'me',
              email: 'me@example.test',
              role: 'user',
            ),
          ),
          openWebUiChatSettingsAccessProvider.overrideWith(
            (ref) async => OpenWebUiChatSettingsAccess.all,
          ),
          appSettingsProvider.overrideWith(() => settings),
        ]);
        expect(c.read(appDatabaseProvider), same(other));
        await tester.tap(saveButton());
        await settle(tester);

        expect(
          find.byKey(const ValueKey('chat-settings-failure')),
          findsOneWidget,
        );
        expect(find.text(_en.chatSettingsOwnerChanged), findsOneWidget);
        // Still open, still holding what was typed, and nothing was written.
        expect(find.text(_en.chatSettingsTitle), findsOneWidget);
        expect(saveEnabled(tester), isTrue);
        expect(
          tester
              .widget<TextField>(
                find.descendant(
                  of: field('temperature'),
                  matching: find.byType(TextField),
                ),
              )
              .controller!
              .text,
          '0.9',
        );
        expect(await stored(tester, 'c1'), {'temperature': 0.2});
        expect(await stored(tester, 'c1', database: other), {'seed': 100});
      },
    );
  });

  group('a chat that does not exist yet', () {
    testWidgets('edits seed the next chat and touch no database', (
      tester,
    ) async {
      final c = await openSheet(tester);

      await tester.tap(
        find.byKey(const ValueKey('chat-settings-system-custom')),
      );
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('chat-settings-system-field')),
          matching: find.byType(TextField),
        ),
        'Draft prompt',
      );
      await typeInto(tester, field('seed'), '3');
      await tester.tap(saveButton());
      await settle(tester);

      expect(c.read(pendingOpenWebUiChatSettingsProvider), {
        'system': 'Draft prompt',
        'seed': 3,
      });
      expect(await tester.runAsync(() => db.select(db.chats).get()), isEmpty);
    });
  });

  testWidgets('an account\'s temporary chat keeps what is saved though a '
      'direct connection answered last', (tester) async {
    final at = DateTime.utc(2026, 7, 13);
    final c = await openSheet(
      tester,
      active: Conversation(
        id: 'local:socket_temp',
        title: 'Tides',
        createdAt: at,
        updatedAt: at,
        metadata: const {'backend': kDirectTransport},
        messages: [
          for (final transport in [null, kDirectTransport])
            ChatMessage(
              id: 'answer-$transport',
              role: 'assistant',
              content: 'High at noon.',
              timestamp: at,
              metadata: {'transport': ?transport},
            ),
        ],
      ),
    );

    await typeInto(tester, field('seed'), '3');
    await tester.tap(saveButton());
    await settle(tester);

    expect(c.read(activeConversationProvider)!.chatParams, {'seed': 3});
  });

  group('unsaved edits', () {
    testWidgets('hold the editor open for a tapped notification, which '
        'closes it while there are none', (tester) async {
      await openSheet(tester, active: null);
      expect(NavigationService.closeOverChat(), isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(OpenWebUiChatSettingsSheet), findsNothing);

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await typeInto(tester, field('seed'), '3');
      expect(NavigationService.closeOverChat(), isFalse);
      await tester.pumpAndSettle();
      expect(fieldText(tester, 'seed'), '3');
    });

    testWidgets('Save stays off until something changes', (tester) async {
      final params = {'temperature': 0.2};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      expect(saveEnabled(tester), isFalse);
      await typeInto(tester, field('temperature'), '0.5');
      expect(saveEnabled(tester), isTrue);
      await typeInto(tester, field('temperature'), '0.2');
      expect(saveEnabled(tester), isFalse);
    });

    testWidgets('closing a clean sheet does not ask', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await tester.tap(closeButton());
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsNothing);
    });

    testWidgets('Close with edits asks; Keep Editing keeps them', (
      tester,
    ) async {
      final params = {'temperature': 0.2};
      await tester.runAsync(() => seed('c1', params));
      await openSheet(tester, active: _conversation('c1', chatParams: params));

      await typeInto(tester, field('temperature'), '1.5');
      await tester.tap(closeButton());
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsOneWidget);
      await tester.tap(keepEditingButton());
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsOneWidget);
      expect(fieldText(tester, 'temperature'), '1.5');
      expect(saveEnabled(tester), isTrue);

      await tester.tap(closeButton());
      await tester.pumpAndSettle();
      await tester.tap(discardButton());
      await settle(tester);

      expect(find.text(_en.chatSettingsTitle), findsNothing);
      expect(await stored(tester, 'c1'), {'temperature': 0.2});
    });

    testWidgets('tapping outside with edits asks first', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await typeInto(tester, field('seed'), '7');
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsOneWidget);
      await tester.tap(keepEditingButton());
      await tester.pumpAndSettle();
      expect(find.text(_en.chatSettingsTitle), findsOneWidget);
      expect(fieldText(tester, 'seed'), '7');
    });

    testWidgets('tapping outside a clean sheet closes it', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsNothing);
    });

    testWidgets('swiping the form down with edits asks instead of closing', (
      tester,
    ) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await typeInto(tester, field('seed'), '7');
      await tester.fling(
        find.text(_en.chatSettingsSystemPrompt),
        const Offset(0, 3000),
        3000,
      );
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsOneWidget);
      await tester.tap(keepEditingButton());
      await tester.pumpAndSettle();
      expect(find.text(_en.chatSettingsTitle), findsOneWidget);
      expect(fieldText(tester, 'seed'), '7');
    });

    testWidgets('swiping the header down with edits asks instead of closing', (
      tester,
    ) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await typeInto(tester, field('seed'), '7');
      await tester.fling(
        find.text(_en.chatSettingsTitle),
        const Offset(0, 600),
        2000,
      );
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsOneWidget);
      await tester.tap(discardButton());
      await tester.pumpAndSettle();
      expect(find.text(_en.chatSettingsTitle), findsNothing);
    });

    testWidgets('while a save is on its way nothing asks or closes, and the '
        'save then closes the sheet', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      Completer<void>? gate;
      final container = await openSheet(
        tester,
        active: _conversation('c1'),
        accessGate: () async => gate?.future,
      );

      await typeInto(tester, field('seed'), '7');
      // The save reads the permissions first; holding them holds the save.
      gate = Completer<void>();
      container.invalidate(openWebUiChatSettingsAccessProvider);
      await tester.tap(saveButton());
      await tester.pump();

      await tester.tap(closeButton(), warnIfMissed: false);
      await tester.pump();
      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      await tester.tapAt(const Offset(10, 10));
      await tester.pump();
      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsOneWidget);

      gate.complete();
      await settle(tester);
      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsNothing);
      expect((await stored(tester, 'c1'))!['seed'], 7);
    });

    testWidgets('swiping a clean sheet down closes it', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      await tester.fling(
        find.text(_en.chatSettingsSystemPrompt),
        const Offset(0, 3000),
        3000,
      );
      await tester.pumpAndSettle();

      expect(find.text(_en.workspaceEditorDiscardTitle), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsNothing);
    });
  });

  group('wording', () {
    test('the description and the empty-prompt note name the default choice '
        'as it is labelled, in every language', () {
      for (final locale in AppLocalizations.supportedLocales) {
        final l10n = lookupAppLocalizations(locale);
        final label = l10n.chatSettingsInherit;
        expect(
          l10n.chatSettingsDescription,
          contains(label),
          reason: '$locale chatSettingsDescription',
        );
        expect(
          l10n.chatSettingsSystemPromptEmptyNote,
          contains(label),
          reason: '$locale chatSettingsSystemPromptEmptyNote',
        );
      }
      expect(
        lookupAppLocalizations(const Locale('fr')).chatSettingsInherit,
        'Votre valeur par défaut',
      );
    });

    testWidgets('unset settings read as the user\'s own default', (
      tester,
    ) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('chat-settings-system-inherit')),
          matching: find.text(_en.chatSettingsInherit),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: field('stop'),
          matching: find.text(_en.chatSettingsStopHint),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('(a, b)'), findsNothing);
      expect(
        find.descendant(
          of: field('temperature'),
          matching: find.text(_en.chatSettingsInherit),
        ),
        findsOneWidget,
      );
    });

    testWidgets('choices announce whether they are selected', (tester) async {
      await tester.runAsync(() => seed('c1', {}));
      await openSheet(tester, active: _conversation('c1'));
      final handle = tester.ensureSemantics();

      expect(
        tester.getSemantics(
          find.byKey(const ValueKey('chat-settings-system-inherit')),
        ),
        isSemantics(
          label: _en.chatSettingsInherit,
          isButton: true,
          isSelected: true,
          hasSelectedState: true,
          isEnabled: true,
          hasEnabledState: true,
          hasTapAction: true,
        ),
      );
      handle.dispose();
    });
  });

  group('when the editor is not available', () {
    testWidgets('Advanced off shows what applies and offers to turn it on', (
      tester,
    ) async {
      await openSheet(
        tester,
        advanced: false,
        active: _conversation(
          'c1',
          chatParams: {'system': '', 'temperature': 0.2, 'top_k': null},
        ),
      );

      expect(find.text(_en.chatSettingsApplied), findsOneWidget);
      expect(find.text(_en.chatSettingTemperature), findsOneWidget);
      expect(find.text('0.2'), findsOneWidget);
      expect(find.text(_en.chatSettingsModelDefault), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-settings-save')), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey('chat-settings-turn-on-advanced')),
      );
      await settle(tester);

      expect(settings.turnedOn, [true]);
      // The same sheet now holds the editor instead of closing.
      expect(find.text(_en.chatSettingsApplied), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsOneWidget);
      expect(saveButton(), findsOneWidget);
      expect(fieldText(tester, 'temperature'), '0.2');
    });

    testWidgets(
      'an account that may not edit sees the summary without the button',
      (tester) async {
        await openSheet(
          tester,
          access: OpenWebUiChatSettingsAccess.denied,
          active: _conversation('c1', chatParams: {'seed': 4}),
        );

        expect(find.text(_en.chatSettingsApplied), findsOneWidget);
        expect(
          find.byKey(const ValueKey('chat-settings-turn-on-advanced')),
          findsNothing,
        );
      },
    );

    testWidgets('nothing opens when there is nothing to show', (tester) async {
      await openSheet(tester, advanced: false, active: _conversation('c1'));

      expect(find.text(_en.chatSettingsApplied), findsNothing);
      expect(find.text(_en.chatSettingsTitle), findsNothing);
    });
  });
}
