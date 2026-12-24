import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart' show InMemoryKeyValueStore;
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_effort_row.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show serverModelReasoningEffortProvider, setReasoningEffortForModel;
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _NoPersonalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _WorkspaceApi extends ApiService {
  _WorkspaceApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'effort-test',
          name: 'Effort test',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  final details = Completer<Map<String, dynamic>?>();

  @override
  Future<Map<String, dynamic>?> getModelDetails(String modelId) =>
      details.future;
}

/// An account whose settings cannot be saved.
class _UnsavableApi extends ApiService {
  _UnsavableApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'controls-test',
          name: 'Controls test',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>?> getModelDetails(String modelId) async => null;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async => <String, dynamic>{};

  @override
  Future<ModelControlChoices> updateUserModelControlChoice({
    required String modelId,
    required String controlKey,
    required String? value,
  }) => Future.error(StateError('offline'));
}

/// The sign-in session, which [replace] ends.
class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void replace() => state = Object();
}

final _session = NotifierProvider<_Session, Object>(_Session.new);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final presentChannel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentModelSelector',
    NativeSheetHostApi.pigeonChannelCodec,
  );
  final effortChannel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.updateModelSelectorReasoningEffort',
    NativeSheetHostApi.pigeonChannelCodec,
  );
  final controlsChannel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.updateModelSelectorModelControls',
    NativeSheetHostApi.pigeonChannelCodec,
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    PreferencesStore.debugReset();
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
  });
  tearDown(() {
    messenger.setMockDecodedMessageHandler<Object?>(presentChannel, null);
    messenger.setMockDecodedMessageHandler<Object?>(effortChannel, null);
    messenger.setMockDecodedMessageHandler<Object?>(controlsChannel, null);
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    PreferencesStore.debugReset();
  });

  testWidgets('native effort pick survives closing and reopening after the '
      'workspace capability probe', (tester) async {
    // Only the private detail response reveals reasoning support. The catalog
    // deliberately omits params, as Open WebUI does for workspace models.
    final model = Model.fromJson({
      'id': 'workspace-model',
      'name': 'Workspace model',
      'info': {
        'id': 'workspace-model',
        'user_id': 'owner',
        'base_model_id': 'custom-model',
        'meta': {
          'capabilities': {'reasoning_effort': true},
        },
      },
    });
    final api = _WorkspaceApi();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        authTokenProvider3.overrideWithValue(null),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        personalizationSettingsProvider.overrideWith(_NoPersonalization.new),
        appLocaleProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        appDatabaseProvider.overrideWith((ref) => throw StateError('unused')),
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => OpenWebUiChatSettingsAccess.denied,
        ),
      ],
    );
    addTearDown(container.dispose);

    late BuildContext context;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (value) {
              context = value;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    final requests = <PlatformNativeSheetModelSelectorRequest>[];
    var dismissed = Completer<Object?>();
    addTearDown(() {
      if (!dismissed.isCompleted) dismissed.complete(<Object?>[null]);
    });
    messenger.setMockDecodedMessageHandler<Object?>(presentChannel, (
      message,
    ) async {
      requests.add(
        (message! as List<Object?>).single!
            as PlatformNativeSheetModelSelectorRequest,
      );
      return dismissed.future;
    });
    final hydratedValues = <String>[];
    messenger.setMockDecodedMessageHandler<Object?>(effortChannel, (
      message,
    ) async {
      hydratedValues.add((message! as List<Object?>)[1]! as String);
      return <Object?>[null];
    });

    // Complete the private capability probe before opening the sheet. Its
    // previous observer stops listening once the native presentation begins.
    final probe = container.listen(
      serverModelReasoningEffortProvider(model),
      (_, _) {},
    );
    api.details.complete({
      'params': {'reasoning_effort': 'automatic'},
      'write_access': true,
    });
    await container.read(serverModelReasoningEffortProvider(model).future);
    final service = container.read(nativeSheetHydrationServiceProvider);
    Future<String?> open() => service.presentModelSelector(
      context,
      title: 'Models',
      models: [model],
      selectedModelId: model.id,
    );
    final first = open();
    probe.close();
    await tester.pump();
    await tester.pump();
    check(requests).length.equals(1);
    check(requests.single.reasoningEffortValue).equals('automatic');
    check(requests.single.reasoningEffortOptions).contains('high');

    // A native sheet has no Flutter widget watching the effort provider.
    // Let automatic disposal run before the user chooses High.
    await tester.pump(const Duration(seconds: 1));
    NativeSheetBridge.instance.onReasoningEffortChanged(
      PlatformNativeSheetReasoningEffortChangedEvent(value: 'high'),
    );
    await tester.pump();
    await tester.pump();
    dismissed.complete(<Object?>[null]);
    await tester.pump();
    await first;
    await tester.pump();

    dismissed = Completer<Object?>();
    hydratedValues.clear();
    final reopened = open();
    await container.read(serverModelReasoningEffortProvider(model).future);
    // The bridge's update queue awaits a future created outside the fake clock.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();
    check(requests).length.equals(2);
    final displayedValue = hydratedValues.isEmpty
        ? requests.last.reasoningEffortValue
        : hydratedValues.last;
    check(displayedValue).equals('high');
    check(
      jsonDecode(
        PreferencesStore.getString(PreferenceKeys.reasoningEffortByModel)!,
      ),
    ).isA<Map>().deepEquals({'openwebui:effort-test:workspace-model': 'high'});
    dismissed.complete(<Object?>[null]);
    await tester.pump();
    await reopened;
  });

  testWidgets('a control pick that cannot be saved is taken back on the '
      'native sheet', (tester) async {
    final model = Model.fromJson({
      'id': 'agent:t1:codex:gpt-5.1',
      'name': 'Codex · gpt-5.1',
      'info': {
        'params': {
          'model_controls': {
            'service_tier': {
              'label': 'Service tier',
              'options': {
                'flex': {'label': 'Flex'},
              },
            },
          },
        },
      },
    });
    final api = _UnsavableApi();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        authTokenProvider3.overrideWithValue(null),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        personalizationSettingsProvider.overrideWith(_NoPersonalization.new),
        appLocaleProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        appDatabaseProvider.overrideWith((ref) => throw StateError('unused')),
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => OpenWebUiChatSettingsAccess.denied,
        ),
      ],
    );
    addTearDown(container.dispose);

    late BuildContext context;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (value) {
              context = value;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    final requests = <PlatformNativeSheetModelSelectorRequest>[];
    final dismissed = Completer<Object?>();
    addTearDown(() {
      if (!dismissed.isCompleted) dismissed.complete(<Object?>[null]);
    });
    messenger.setMockDecodedMessageHandler<Object?>(presentChannel, (
      message,
    ) async {
      requests.add(
        (message! as List<Object?>).single!
            as PlatformNativeSheetModelSelectorRequest,
      );
      return dismissed.future;
    });
    final restored = <List<PlatformNativeSheetModelControl>>[];
    messenger.setMockDecodedMessageHandler<Object?>(controlsChannel, (
      message,
    ) async {
      final args = message! as List<Object?>;
      check(args.first).equals(requests.single.presentationId);
      restored.add(
        (args[1]! as List<Object?>).cast<PlatformNativeSheetModelControl>(),
      );
      return <Object?>[null];
    });

    final opened = container
        .read(nativeSheetHydrationServiceProvider)
        .presentModelSelector(
          context,
          title: 'Models',
          models: [model],
          selectedModelId: model.id,
          includeModelControls: true,
        );
    for (var i = 0; i < 5 && requests.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    check(requests.single.modelControls.single)
      ..has((c) => c.key, 'key').equals('service_tier')
      ..has((c) => c.value, 'value').isNull();

    // The sheet already shows Flex when it reports the pick.
    NativeSheetBridge.instance.onModelControlChanged(
      PlatformNativeSheetModelControlChangedEvent(
        key: 'service_tier',
        value: 'flex',
      ),
    );
    for (var i = 0; i < 5 && restored.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    check(restored.single.single)
      ..has((c) => c.key, 'key').equals('service_tier')
      ..has((c) => c.value, 'value').isNull();

    dismissed.complete(<Object?>[null]);
    await tester.pump();
    await opened;
  });

  group('in a chat with an effort of its own', () {
    const model = Model(id: 'gpt-5', name: 'GPT-5');

    Conversation conversation(String id, String effort) {
      final now = DateTime.utc(2026, 12, 24);
      return Conversation(
        id: id,
        title: 'Kiln notes',
        createdAt: now,
        updatedAt: now,
        chatParams: {'reasoning_effort': effort},
      );
    }

    /// The model's own pick is High; the chat sends [effort], and can't change
    /// it once [access] says so.
    Future<ProviderContainer> chat({
      String effort = 'low',
      Future<OpenWebUiChatSettingsAccess> Function()? access,
    }) async {
      final api = _UnsavableApi();
      addTearDown(api.dispose);
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          authTokenProvider3.overrideWithValue(null),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_session),
          ),
          personalizationSettingsProvider.overrideWith(_NoPersonalization.new),
          appLocaleProvider.overrideWithValue(null),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          openWebUiAccountAvailableProvider.overrideWithValue(true),
          appDatabaseProvider.overrideWith((ref) => throw StateError('unused')),
          openWebUiChatSettingsAccessProvider.overrideWith(
            (ref) async =>
                await access?.call() ?? OpenWebUiChatSettingsAccess.denied,
          ),
        ],
      );
      addTearDown(container.dispose);
      await setReasoningEffortForModel(container.read, model, 'high');
      container
          .read(activeConversationProvider.notifier)
          .set(conversation('chat-kiln', effort));
      return container;
    }

    /// The row of a sheet opened now; [onShow] runs before each answer.
    NativeSheetEffortRow openRow(
      ProviderContainer container,
      List<String> shown, {
      void Function(NativeSheetEffortRow row)? onShow,
    }) {
      late final NativeSheetEffortRow row;
      return row = container.read(
        Provider(
          (ref) => NativeSheetEffortRow(ref, model, 'sheet', ({
            required presentationId,
            required value,
            required options,
            required allowsCustom,
            onReasoningEffortChanged,
          }) async {
            check(onReasoningEffortChanged).isNotNull();
            check(options).contains('high');
            shown.add(value);
            onShow?.call(row);
          }),
        ),
      );
    }

    Future<void> refused(Future<void> pick) =>
        check(pick).throws<OpenWebUiChatSettingsException>();

    test('a refused pick puts back what its own chat sends', () async {
      for (final (effort, shows) in [
        ('low', 'low'),
        // Saved elsewhere: not a value the sheet takes as it is.
        ('Very High', 'very-high'),
      ]) {
        final container = await chat(effort: effort);
        final shown = <String>[];
        final row = openRow(container, shown);
        await refused(row.pick('medium'));
        check(shown).deepEquals([shows]);

        // Another chat came to the front while the sheet stayed open.
        container
            .read(activeConversationProvider.notifier)
            .set(conversation('chat-glaze', 'minimal'));
        await refused(row.pick('medium'));
        check(shown).deepEquals([shows, shows]);

        // Another session: whose effort it is can't be told any more.
        container.read(_session.notifier).replace();
        await refused(row.pick('medium'));
        check(shown).deepEquals([shows, shows]);
      }
    });

    test('a refused pick never replaces a newer one', () async {
      final answer = Completer<OpenWebUiChatSettingsAccess>();
      var access = answer.future;
      final container = await chat(access: () => access);
      // Kept in memory only, so a pick can be saved without a database.
      container
          .read(activeConversationProvider.notifier)
          .set(conversation('local:socket_kiln', 'low'));
      final shown = <String>[];
      Future<void>? crossing;
      final row = openRow(
        container,
        shown,
        // A tap on the sheet, accepted, as the refused picks are put back.
        onShow: (row) {
          if (crossing != null) return;
          access = Future.value(OpenWebUiChatSettingsAccess.all);
          container.invalidate(openWebUiChatSettingsAccessProvider);
          crossing = row.pick('max');
        },
      );
      final older = refused(row.pick('medium'));
      final newer = refused(row.pick('minimal'));
      answer.complete(OpenWebUiChatSettingsAccess.denied);
      await older;
      await newer;
      await crossing;
      check(shown).deepEquals(['low', 'max']);
    });

    testWidgets('the sheet opens with what goes out', (tester) async {
      final container = await chat();
      container.listen(serverModelReasoningEffortProvider(model), (_, _) {});
      await container.read(serverModelReasoningEffortProvider(model).future);
      late BuildContext context;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Builder(
              builder: (value) {
                context = value;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      final shown = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(presentChannel, (
        message,
      ) async {
        final request =
            (message! as List<Object?>).single!
                as PlatformNativeSheetModelSelectorRequest;
        shown.add(request.reasoningEffortValue);
        return <Object?>[null];
      });
      final opened = container
          .read(nativeSheetHydrationServiceProvider)
          .presentModelSelector(
            context,
            title: 'Models',
            models: [model],
            selectedModelId: model.id,
          );
      await tester.runAsync(() => opened);
      check(shown).deepEquals(['low']);
    });
  });
}
