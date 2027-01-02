import 'dart:async';

import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart'
    show nativeSheetHydrationServiceProvider;
import 'package:conduit/main.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatWakelockCoordinatorProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart' show Scaffold, ThemeMode;
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/theme/theme_providers.dart' show appThemeModeProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _server = ServerConfig(
  id: 'test-server',
  name: 'Test Server',
  url: 'https://example.com',
  isActive: true,
);

class _MockOptimizedStorageService extends Mock
    implements OptimizedStorageService {}

class _NoModels extends Models {
  /// What every read throws, while set.
  static Object? down;

  @override
  Future<List<Model>> build() async {
    // After the settings have answered.
    await Future<void>.delayed(Duration.zero);
    if (down case final error?) throw error;
    return const <Model>[];
  }
}

class _MemoryOn extends PersonalizationSettings {
  /// Holds each read until completed, when set.
  static Completer<void>? gate;

  /// What the next read throws, once, when set.
  static Object? failure;

  /// What every read throws, while set.
  static Object? down;

  /// What every change of them throws, while set.
  static Object? refusal;
  static final changes = <Object?>[];

  /// Which of [changes] throws, by its place, when only one does.
  static int? refusedAt;

  /// Holds each change until completed, when set.
  static Completer<void>? changeGate;

  Future<ServerUserSettings> _change(
    Object? to,
    ServerUserSettings Function(ServerUserSettings) apply,
  ) async {
    final place = changes.length;
    changes.add(to);
    final before = state.requireValue;
    final shown = AsyncData(apply(before));
    state = shown;
    await changeGate?.future;
    if (refusal != null || place == refusedAt) {
      // Unless it was changed again since.
      if (identical(state, shown)) state = AsyncData(before);
      throw refusal ?? StateError('server unavailable');
    }
    return state.requireValue;
  }

  @override
  Future<ServerUserSettings> setMemoryEnabled(bool enabled) =>
      _change(enabled, (s) => s.copyWith(memoryEnabled: enabled));

  @override
  Future<ServerUserSettings> setSystemPrompt(String? prompt) =>
      _change(prompt, (s) => s.copyWith(systemPrompt: prompt));

  /// How often it was read.
  static int reads = 0;

  @override
  Future<ServerUserSettings> build() async {
    reads++;
    await gate?.future;
    if (down case final error?) throw error;
    if (failure case final error?) {
      failure = null;
      throw error;
    }
    return const ServerUserSettings(memoryEnabled: true);
  }

  /// They come from elsewhere, as when another page changes them.
  void arrive() =>
      state = const AsyncData(ServerUserSettings(memoryEnabled: true));
}

class _IdleStartup extends AppStartupFlow {
  @override
  FutureOr<void> build() {}

  @override
  void start() {}
}

class _IdleQuickActions extends QuickActionsCoordinator {
  @override
  FutureOr<void> build() {}
}

/// Checks no server addresses: the mocked storage keeps no servers, and a
/// check failing to read them would wait to run again past the test.
class _IdleRoutes extends OpenWebUiRouteResolver {
  @override
  OpenWebUiRouteStatus build() => const OpenWebUiRouteStatus();
}

final _applyDetailPatchChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

/// An alert over the sheet.
final _presentAlertChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentAlert',
  NativeSheetHostApi.pigeonChannelCodec,
);

/// Closing a page of the sheet, which the sheet always does.
final _closeDetailChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.closeDetail',
  NativeSheetHostApi.pigeonChannelCodec,
);

ServerMemory _memory({String? type, String? path}) => ServerMemory(
  id: 'm1',
  userId: 'user-1',
  content: 'Prefers metric units',
  updatedAtEpoch: 10,
  createdAtEpoch: 1,
  type: type,
  path: path,
);

typedef _Write = ({String content, String? type, String? path});

/// An [ApiService] that serves one memory and records what reached the server.
final class _MemoriesApi extends ApiService {
  _MemoriesApi() : super(serverConfig: _server, workerManager: WorkerManager());

  Map<String, dynamic> permissions = const {};

  /// How many writes the server refuses before it takes one.
  int failingWrites = 0;

  /// Whether it refuses the edits, and takes the rest.
  bool refusesEdits = false;

  /// Holds each write back until completed, when set.
  Completer<void>? writeGate;
  final adds = <_Write>[];
  final updates = <_Write>[];
  final deleted = <String>[];

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await rightsGate?.future;
    return permissions;
  }

  /// What reading the list throws, when set.
  Object? listFailure;

  /// Holds what the account may do back until completed, when set.
  Completer<void>? rightsGate;

  @override
  Future<List<ServerMemory>> getMemories({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (listFailure case final failure?) throw failure;
    return [_memory(type: 'context', path: 'projects/conduit')];
  }

  @override
  Future<ServerMemory> createMemory({
    required String content,
    String type = ServerMemory.userType,
    String? path,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await _refuseIfFailing();
    adds.add((content: content, type: type, path: path));
    return ServerMemory(
      id: 'm2',
      userId: 'user-1',
      content: content,
      updatedAtEpoch: 20,
      createdAtEpoch: 20,
      type: type,
      path: path,
    );
  }

  @override
  Future<ServerMemory> updateMemory({
    required String memoryId,
    required String content,
    String? type,
    String? path,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await _refuseIfFailing();
    if (refusesEdits) throw StateError('server unavailable');
    updates.add((content: content, type: type, path: path));
    return _memory(type: type, path: path);
  }

  Future<void> _refuseIfFailing() async {
    await writeGate?.future;
    if (failingWrites > 0) {
      failingWrites--;
      throw StateError('server unavailable');
    }
  }

  @override
  Future<void> deleteMemory(
    String memoryId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await _refuseIfFailing();
    deleted.add(memoryId);
  }
}

/// The real app with an Open WebUI account, driven the way the iOS sheet
/// drives it: through [NativeSheetBridge].
final class _NativeSettings {
  _NativeSettings(this.tester, this.api, this.container);

  final WidgetTester tester;
  final _MemoriesApi api;
  final ProviderContainer container;
  final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];
  Object epoch = Object();

  PlatformNativeSheetApplyDetailPatchRequest patch(String detailId) =>
      patches.lastWhere((patch) => patch.detailId == detailId);

  /// The rows of a page as it was drawn last, by itself or with the page that leads
  /// to it.
  List<PlatformNativeSheetItem> items(String detailId) {
    for (final patch in patches.reversed) {
      if (patch.detailId == detailId) {
        return [
          ...patch.items,
          for (final section in patch.sections) ...section.items,
        ];
      }
      for (final page in patch.detailSheets ?? const []) {
        if (page.id == detailId) {
          return [
            ...page.items,
            for (final section in page.sections) ...section.items,
          ];
        }
      }
    }
    throw StateError('$detailId was never drawn');
  }

  Future<void> detailAppeared(String detailId) async {
    NativeSheetBridge.instance.onDetailAppeared(
      PlatformNativeSheetDetailAppearedEvent(detailId: detailId),
    );
    await tester.pumpAndSettle();
  }

  /// A tap or edit in the native sheet. Rows that close the sheet send their
  /// action id as the control id.
  Future<void> control(String id, Object? value) async {
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(id: id, value: value),
    );
    await tester.pumpAndSettle();
  }

  /// Another user signing in on the same server: same [ApiService], new
  /// auth session.
  void switchAccount() {
    epoch = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
  }
}

Future<_NativeSettings> _pumpApp(
  WidgetTester tester, {
  bool advanced = false,
}) async {
  if (advanced) {
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    await PreferencesStore.put(PreferenceKeys.advancedFeaturesEnabled, true);
  }
  final api = _MemoriesApi();
  late final _NativeSettings native;
  final storage = _MockOptimizedStorageService();
  when(storage.getThemeMode).thenReturn(null);
  when(storage.getThemePaletteId).thenReturn(null);
  when(storage.getLocaleCode).thenReturn(null);
  when(storage.getReviewerMode).thenAnswer((_) async => false);
  when(storage.getServerConfigs).thenAnswer((_) async => const [_server]);
  when(storage.getServerConfigsStrict).thenAnswer((_) async => const [_server]);
  when(storage.getActiveServerId).thenAnswer((_) async => _server.id);
  when(() => storage.isUncommittedServerConfigCandidate(any()))
      .thenReturn(false);
  final container = ProviderContainer(
    overrides: [
      optimizedStorageServiceProvider.overrideWithValue(storage),
      modelsProvider.overrideWith(_NoModels.new),
      personalizationSettingsProvider.overrideWith(_MemoryOn.new),
      apiServiceProvider.overrideWithValue(api),
      currentUserProvider2.overrideWithValue(
        const User(
          id: 'user-1',
          username: 'user',
          email: 'user@example.com',
          role: 'user',
        ),
      ),
      openWebUiAuthSessionEpochProvider.overrideWith((ref) => native.epoch),
      appStartupFlowProvider.overrideWith(_IdleStartup.new),
      quickActionsCoordinatorProvider.overrideWith(_IdleQuickActions.new),
      openWebUiRouteResolverProvider.overrideWith(_IdleRoutes.new),
      userScopedProviderCleanupProvider.overrideWithValue(null),
      chatWakelockCoordinatorProvider.overrideWithValue(null),
      goRouterProvider.overrideWithValue(
        GoRouter(
          navigatorKey: NavigationService.navigatorKey,
          routes: [GoRoute(path: '/', builder: (_, _) => const Scaffold())],
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  native = _NativeSettings(tester, api, container);

  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
        message,
      ) async {
        native.patches.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetApplyDetailPatchRequest,
        );
        return <Object?>[true];
      });
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockDecodedMessageHandler<Object?>(
        _closeDetailChannel,
        (_) async => <Object?>[true],
      );

  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const ConduitApp()),
  );
  await tester.pumpAndSettle();
  await container.read(activeServerProvider.future);
  return native;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => registerFallbackValue(_server));

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    // A notice shows in the app's window only while no Settings sheet is over it.
    NativeSheetBridge.instance.debugSettingsSheetOpen = false;
  });

  tearDown(() {
    _MemoryOn.gate = null;
    _MemoryOn.failure = null;
    _MemoryOn.refusal = null;
    _MemoryOn.changeGate = null;
    _MemoryOn.refusedAt = null;
    _MemoryOn.changes.clear();
    PreferencesStore.debugReset();
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_closeDetailChannel, null);
  });

  group('with Advanced off', () {
    testWidgets('the native memory editor stays a content box that saves a '
        'user memory', (tester) async {
      final native = await _pumpApp(tester);

      await native.detailAppeared('memory-manage');
      final add = native
          .patch('memory-manage')
          .detailSheets!
          .singleWhere((detail) => detail.id == 'memory-add');
      expect(add.confirmActionId, isNull);
      expect(add.items.map((item) => item.id), ['memory-add-content']);
      final edit = native
          .patch('memory-manage')
          .detailSheets!
          .singleWhere((detail) => detail.id == 'memory-edit:m1');
      expect(
        edit.sections.expand((section) => section.items).map((item) => item.id),
        isNot(contains('memory-type:m1')),
      );

      await native.control('memory-add-content', 'I prefer metric units');

      expect(native.api.adds, [
        (content: 'I prefer metric units', type: 'user', path: null),
      ]);
    });
  });

  group('a write the server refuses', () {
    testWidgets('puts the Memory switch back and says so', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('personalization-memory');
      bool shown() => native
              .items('personalization-memory')
              .singleWhere((row) => row.id == 'memory-enabled')
              .value! as bool;
      expect(shown(), isTrue);
      final drawn = native.patches.length;

      _MemoryOn.refusal = StateError('server unavailable');
      await native.control('memory-enabled', false);
      expect(native.patches.length, greaterThan(drawn));
      expect(shown(), isTrue);
      expect(find.text(AppLocalizationsEn().errorMessage), findsOneWidget);

      // Drawn again for that, the page follows the next one.
      _MemoryOn.refusal = null;
      await native.control('memory-enabled', false);
      expect(shown(), isFalse);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });

    testWidgets('leaves the Memory switch as the account has it, whichever of '
        'three quick flips was refused', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('personalization-memory');
      for (final refused in [0, 1, 2]) {
        _MemoryOn.changes.clear();
        _MemoryOn.refusedAt = refused;
        final gate = _MemoryOn.changeGate = Completer<void>();
        final before = native.container
            .read(personalizationSettingsProvider)
            .requireValue
            .memoryEnabled;
        for (final to in [!before, before, !before]) {
          await native.control('memory-enabled', to);
        }
        gate.complete();
        await tester.pumpAndSettle();

        expect(_MemoryOn.changes, [!before, before, !before]);
        final has = native.container
            .read(personalizationSettingsProvider)
            .requireValue
            .memoryEnabled;
        expect(has, refused == 2 ? before : !before);
        expect(
          native
              .items('personalization-memory')
              .singleWhere((row) => row.id == 'memory-enabled')
              .value,
          has,
          reason: 'flip $refused refused',
        );
        // One that a later flip replaced is no failure.
        expect(
          find.text(AppLocalizationsEn().errorMessage),
          refused == 2 ? findsOneWidget : findsNothing,
        );
        await tester.pumpAndSettle(const Duration(seconds: 10));
      }
    });

    testWidgets('of the same system prompt sent twice, an older answer says '
        'nothing of the newer one', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('system-prompt');
      _MemoryOn.refusedAt = 1;
      final gate = _MemoryOn.changeGate = Completer<void>();
      for (final text in ['In rhyme.', 'In prose.', 'In rhyme.']) {
        await native.control('system-prompt', text);
      }
      gate.complete();
      await tester.pumpAndSettle();

      expect(_MemoryOn.changes, ['In rhyme.', 'In prose.', 'In rhyme.']);
      expect(
        native.items('system-prompt').map((row) => (row.id, row.value)),
        [('system-prompt', 'In rhyme.')],
      );
      await native.control(nativeSystemPromptRetryId, null);
      expect(_MemoryOn.changes, hasLength(3));
    });

    testWidgets('says so over the open sheet, which the app itself lies '
        'under', (tester) async {
      final native = await _pumpApp(tester);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final asked = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(_presentAlertChannel, (
        message,
      ) async {
        final alert =
            (message! as List<Object?>).single!
                as PlatformNativeSheetAlertRequest;
        asked.add(alert.title);
        return <Object?>[alert.actions.single.id];
      });
      NativeSheetBridge.instance.debugSettingsSheetOpen = true;
      addTearDown(() {
        NativeSheetBridge.instance.debugSettingsSheetOpen = false;
        messenger.setMockDecodedMessageHandler<Object?>(
          _presentAlertChannel,
          null,
        );
      });
      await native.detailAppeared('personalization-memory');

      _MemoryOn.refusal = StateError('server unavailable');
      await native.control('memory-enabled', false);

      expect(asked, [AppLocalizationsEn().errorMessage]);
      expect(find.text(AppLocalizationsEn().errorMessage), findsNothing);
    });

    testWidgets('keeps the system prompt on its page, and Retry sends it '
        'again', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('system-prompt');
      _MemoryOn.refusal = StateError('server unavailable');
      await native.control('system-prompt', 'Answer in rhyme.');

      final rows = native.items('system-prompt');
      expect(rows.first.title, AppLocalizationsEn().errorMessage);
      expect(
        rows.singleWhere((row) => row.id == 'system-prompt').value,
        'Answer in rhyme.',
      );

      _MemoryOn.refusal = null;
      await native.control(nativeSystemPromptRetryId, null);
      expect(_MemoryOn.changes, ['Answer in rhyme.', 'Answer in rhyme.']);
      expect(
        native.items('system-prompt').map((row) => (row.id, row.value)),
        [('system-prompt', 'Answer in rhyme.')],
      );
    });

    testWidgets('leaves the words typed on in the system prompt while it was '
        'sent', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('system-prompt');
      _MemoryOn.refusal = StateError('server unavailable');
      _MemoryOn.changeGate = Completer<void>();
      Object? drawn() => native
          .items('system-prompt')
          .singleWhere((row) => row.id == 'system-prompt')
          .value;

      // Both kinds of Settings keep what was typed in a field that is drawn
      // again with the text it had.
      await native.control('system-prompt', 'Answer in rhyme.');
      expect(drawn(), 'Answer in rhyme.');
      final before = native.patches.length;
      _MemoryOn.changeGate!.complete();
      await tester.pumpAndSettle();
      expect(native.patches.length, greaterThan(before));
      expect(
        native.items('system-prompt').first.title,
        AppLocalizationsEn().errorMessage,
      );
      expect(drawn(), 'Answer in rhyme.');
    });

    testWidgets('has the system prompt again when its page was left before '
        'the answer', (tester) async {
      final native = await _pumpApp(tester);
      Future<void> leave() async {
        NativeSheetBridge.instance.onDetailLeft(
          PlatformNativeSheetDetailAppearedEvent(detailId: 'system-prompt'),
        );
        await tester.pumpAndSettle();
      }

      List<(String, Object?)> rows() => [
        for (final row in native.items('system-prompt')) (row.id, row.value),
      ];
      await native.detailAppeared('system-prompt');
      _MemoryOn.refusal = StateError('server unavailable');
      _MemoryOn.changeGate = Completer<void>();
      await native.control('system-prompt', 'Answer in rhyme.');
      await leave();
      _MemoryOn.changeGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text(AppLocalizationsEn().errorMessage), findsOneWidget);

      await native.detailAppeared('system-prompt');
      expect(rows(), contains(('system-prompt', 'Answer in rhyme.')));
      expect(rows().map((row) => row.$1), contains(nativeSystemPromptRetryId));

      // Left now, the page has asked whether the words may go.
      await leave();
      await native.detailAppeared('system-prompt');
      expect(rows(), [('system-prompt', '')]);
      await native.control(nativeSystemPromptRetryId, null);
      expect(_MemoryOn.changes, ['Answer in rhyme.']);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });

    testWidgets('has the text of an added memory on Add Memory again, and Retry '
        'sends it', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      native.api.failingWrites = 1;

      await native.control('memory-add-content', 'I prefer metric units');

      final rows = native.items('memory-add');
      expect(rows.first.title, AppLocalizationsEn().errorMessage);
      final retry = rows.singleWhere((row) => row.id == nativeMemoryAddRetryId);
      expect(retry.value, isNull);
      // It had closed as the memory was in the list.
      expect(
        native.container.read(settingsPagesProvider).closeRequests.keys,
        contains('memory-add'),
      );
      expect(find.text(AppLocalizationsEn().errorMessage), findsOneWidget);

      // The Retry row sends the text that failed, as the page's own row does.
      await native.control(retry.id, retry.value);
      expect(native.api.adds.map((write) => write.content), [
        'I prefer metric units',
      ]);
    });

    testWidgets('has the words again, though Settings was used on meanwhile, '
        'until they are let go of', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      Future<void> leave(String page) async {
        NativeSheetBridge.instance.onDetailLeft(
          PlatformNativeSheetDetailAppearedEvent(detailId: page),
        );
        await tester.pumpAndSettle();
      }

      Object? words(String page, String row) =>
          native.items(page).singleWhere((item) => item.id == row).value;
      native.api
        ..failingWrites = 2
        ..writeGate = Completer<void>();
      await native.detailAppeared('memory-edit:m1');
      await native.control('memory-save:m1', 'Prefers metric units always');
      await leave('memory-edit:m1');
      await native.detailAppeared('memory-manage');
      await native.detailAppeared('memory-add');
      await native.control('memory-add-content', 'Lives by the sea');
      await leave('memory-add');
      await native.detailAppeared('memory-manage');
      // At once, though the server has said nothing.
      expect(
        native
            .items('memory-manage')
            .where((row) => row.id.startsWith('memory-edit:'))
            .map((row) => row.title),
        ['Lives by the sea', 'Prefers metric units always'],
      );
      // Typing on the next one as the refusals come.
      await native.detailAppeared('memory-add');
      final drawn = native.patches.length;
      native.api.writeGate!.complete();
      await tester.pumpAndSettle();
      expect(
        native.patches.skip(drawn).expand(
          (patch) => [patch.detailId, ...?patch.detailSheets?.map((s) => s.id)],
        ),
        isNot(contains('memory-add')),
      );
      expect(find.text(AppLocalizationsEn().errorMessage), findsWidgets);

      await leave('memory-add');
      await native.detailAppeared('memory-manage');
      expect(words('memory-add', 'memory-add-content'), 'Lives by the sea');
      expect(
        words('memory-edit:m1', 'memory-save:m1'),
        'Prefers metric units always',
      );
      expect(
        native
            .items('memory-manage')
            .where((row) => row.id.startsWith('memory-edit:'))
            .map((row) => row.title),
        ['Prefers metric units'],
      );

      // Opened, and left: the page has asked whether they may go.
      await native.detailAppeared('memory-add');
      await leave('memory-add');
      await native.detailAppeared('memory-manage');
      expect(words('memory-add', 'memory-add-content'), '');
      await native.control('memory-save-retry:m1', null);
      expect(native.api.updates.single.content, 'Prefers metric units always');
      expect(native.api.adds, isEmpty);
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });

    testWidgets('closes the page of an added memory at once, not one opened '
        'after it', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      final gate = native.api.rightsGate = Completer<void>();
      native.container.invalidate(userPermissionsProvider);
      int closed() =>
          native.container
              .read(settingsPagesProvider)
              .closeRequests['memory-add'] ??
          0;
      await native.control('memory-add-content', 'Lives by the sea');
      expect(closed(), 1);
      await native.detailAppeared('memory-manage');
      await native.detailAppeared('memory-add');
      gate.complete();
      await tester.pumpAndSettle();
      expect(closed(), 1);
    });

    testWidgets('lets go of the words edited in a memory that was still being '
        'added, as of any other', (tester) async {
      final native = await _pumpApp(tester);
      Object? words() => native
          .items('memory-edit:m2')
          .singleWhere((row) => row.id == 'memory-save:m2')
          .value;
      Future<void> toTheList() => native.detailAppeared('memory-manage');
      native.api
        ..refusesEdits = true
        ..writeGate = Completer<void>();
      await toTheList();
      await native.control('memory-add-content', 'Lives by the sea');
      final page = native
          .items('memory-manage')
          .firstWhere((row) => row.title == 'Lives by the sea')
          .id;
      await native.detailAppeared(page);
      await native.control(
        page.replaceFirst('memory-edit:', 'memory-save:'),
        'Lives by the sea now',
      );
      await toTheList();
      native.api.writeGate!.complete();
      await tester.pumpAndSettle();
      await toTheList();
      expect(words(), 'Lives by the sea now');

      await native.detailAppeared('memory-edit:m2');
      NativeSheetBridge.instance.onDetailLeft(
        PlatformNativeSheetDetailAppearedEvent(detailId: 'memory-edit:m2'),
      );
      await toTheList();
      expect(words(), 'Lives by the sea');
      await tester.pumpAndSettle(const Duration(seconds: 10));
    });

    testWidgets('a slow server holds up no change behind the one it is asked '
        'about', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('personalization-memory');
      _MemoryOn.changeGate = Completer<void>();
      native.api.writeGate = Completer<void>();
      await native.control('memory-enabled', false);
      await native.detailAppeared('memory-manage');
      await native.control('memory-delete:m1', true);
      expect(
        native.items('memory-manage').map((row) => row.id),
        contains('memory-empty-info'),
      );
      await native.control('memory-enabled', true);
      expect(_MemoryOn.changes, [false, true]);
      _MemoryOn.changeGate!.complete();
      native.api.writeGate!.complete();
      await tester.pumpAndSettle();
      expect(native.api.deleted, ['m1']);
    });

    testWidgets('Retry sends nothing more once text typed since went in', (
      tester,
    ) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      native.api.failingWrites = 1;
      await native.control('memory-add-content', 'I prefer metric units');

      // Retry tapped with new text in the field: the text is sent first,
      // then the row tapped.
      final retry = native
          .items('memory-add')
          .singleWhere((row) => row.id == nativeMemoryAddRetryId);
      await native.control('memory-add-content', 'I prefer imperial units');
      await native.control(retry.id, retry.value);

      expect(native.api.adds.map((write) => write.content), [
        'I prefer imperial units',
      ]);
    });

    testWidgets("a memory's page says why a save failed, and Retry saves "
        'that text', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      native.api.failingWrites = 1;

      await native.control('memory-save:m1', 'Prefers metric units always');
      final rows = native.items('memory-edit:m1');
      expect(rows.first.title, AppLocalizationsEn().errorMessage);
      final retry = rows.singleWhere((row) => row.id == 'memory-save-retry:m1');

      await native.control(retry.id, retry.value);

      expect(native.api.updates.map((write) => write.content), [
        'Prefers metric units always',
      ]);
      // Saved, the page no longer says it failed.
      expect(
        native.items('memory-edit:m1').map((row) => row.id),
        isNot(contains('memory-save-retry:m1')),
      );
    });

    testWidgets('an outcome that lands after the memory list was opened again '
        'stays off the pages opened since', (tester) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      native.api
        ..failingWrites = 1
        ..writeGate = Completer<void>();
      final drawn = native.patches.length;
      await native.control('memory-add-content', 'I prefer metric units');

      // Back on the list, and Add Memory opened again, before it fails.
      await native.detailAppeared('memory-manage');
      final listed = native.patches.length;
      native.api.writeGate!.complete();
      await tester.pumpAndSettle();

      expect(listed, greaterThan(drawn));
      expect(
        native.patches.skip(listed).map((patch) => patch.detailId),
        isNot(contains('memory-add')),
      );
    });

    testWidgets("a memory's failed text and its Retry stay after its type is "
        'saved', (tester) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');
      native.api.failingWrites = 1;
      await native.control('memory-save:m1', 'Prefers metric units always');

      await native.control('memory-type:m1', 'user');

      expect(native.api.updates.map((write) => write.type), ['user']);
      expect(
        native.items('memory-edit:m1').map((row) => row.id),
        contains('memory-save-retry:m1'),
      );
    });

    testWidgets("a memory's failed text stays when its delete fails too", (
      tester,
    ) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');
      native.api.failingWrites = 2;
      await native.control('memory-save:m1', 'Prefers metric units always');

      await native.control('memory-delete:m1', true);

      expect(
        native
            .items('memory-edit:m1')
            .singleWhere((row) => row.id == 'memory-save:m1')
            .value,
        'Prefers metric units always',
      );
    });

    testWidgets("a change to a memory no longer on the server says so", (
      tester,
    ) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');

      await native.control('memory-type:gone', 'user');

      expect(native.api.updates, isEmpty);
      expect(
        native.items('memory-edit:gone').single.title,
        AppLocalizationsEn().personalizationMemoryGone,
      );
    });

    testWidgets("a memory's Retry does not put back text replaced since", (
      tester,
    ) async {
      final native = await _pumpApp(tester);
      await native.detailAppeared('memory-manage');
      native.api.failingWrites = 1;
      await native.control('memory-save:m1', 'Prefers metric units always');

      // Retry tapped with new text in the field: the text is sent first,
      // then the row tapped.
      final retry = native
          .items('memory-edit:m1')
          .singleWhere((row) => row.id == 'memory-save-retry:m1');
      await native.control('memory-save:m1', 'Prefers imperial units');
      await native.control(retry.id, retry.value);

      expect(native.api.updates.map((write) => write.content), [
        'Prefers imperial units',
      ]);
      expect(
        native.items('memory-edit:m1').map((row) => row.id),
        isNot(contains('memory-save-retry:m1')),
      );
    });
  });

  group('with Advanced on', () {
    testWidgets('Add memory holds the text, type and path until Done', (
      tester,
    ) async {
      final native = await _pumpApp(tester, advanced: true);

      await native.detailAppeared('memory-manage');
      final add = native
          .patch('memory-manage')
          .detailSheets!
          .singleWhere((detail) => detail.id == 'memory-add');
      expect(add.confirmActionId, nativeMemoryNewSaveId);
      expect(
        add.sections.expand((section) => section.items).map((item) => item.id),
        [
          nativeMemoryNewContentId,
          nativeMemoryNewTypeId,
          nativeMemoryNewPathId,
        ],
      );

      await native.control(nativeMemoryNewContentId, 'Repo notes');
      await native.control(nativeMemoryNewTypeId, 'context');
      await native.control(nativeMemoryNewPathId, 'repos/a');
      expect(native.api.adds, isEmpty);
      await native.control(nativeMemoryNewSaveId, true);

      expect(native.api.adds, [
        (content: 'Repo notes', type: 'context', path: 'repos/a'),
      ]);
    });

    testWidgets('an Add Memory page left without Done starts empty the next '
        'time', (tester) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');

      await native.control(nativeMemoryNewContentId, 'Left behind');
      await native.control(nativeMemoryNewTypeId, 'context');
      // Back on the list, then Add Memory again.
      await native.detailAppeared('memory-manage');
      await native.control(nativeMemoryNewSaveId, true);
      expect(native.api.adds, isEmpty);

      await native.control(nativeMemoryNewContentId, 'Fresh');
      await native.control(nativeMemoryNewSaveId, true);
      expect(native.api.adds, [(content: 'Fresh', type: 'user', path: null)]);
    });

    testWidgets('an Add Memory change queued before the page was left is '
        'not kept', (tester) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');
      // A save still on its way holds the changes after it.
      native.api.writeGate = Completer<void>();
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'memory-save:m1',
          value: 'Prefers metric units always',
        ),
      );
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: nativeMemoryNewContentId,
          value: 'Left behind',
        ),
      );
      // Back on the list, then Add Memory again, before the save lands.
      await native.detailAppeared('memory-manage');
      native.api.writeGate!.complete();
      await tester.pumpAndSettle();

      await native.control(nativeMemoryNewSaveId, true);
      expect(native.api.adds, isEmpty);
    });

    testWidgets("a memory's page saves its type and path as they change", (
      tester,
    ) async {
      final native = await _pumpApp(tester, advanced: true);

      await native.detailAppeared('memory-manage');
      final detail = native
          .patch('memory-manage')
          .detailSheets!
          .singleWhere((detail) => detail.id == 'memory-edit:m1');
      final rows = detail.sections.expand((section) => section.items);
      final type = rows.singleWhere((item) => item.id == 'memory-type:m1');
      expect(type.value, 'context');
      expect(
        rows.singleWhere((item) => item.id == 'memory-path:m1').value,
        'projects/conduit',
      );
      expect(rows.map((item) => item.id), contains('memory-delete:m1'));

      await native.control('memory-type:m1', 'user');

      expect(native.api.updates, [
        (content: 'Prefers metric units', type: 'user', path: null),
      ]);
    });
  });

  group('a memory list that cannot be read', () {
    List<String> memoryRows(_NativeSettings native) => [
      for (final item in native.items('personalization-memory')) item.id,
    ];

    testWidgets('with memories off on the server, the Memory page says so '
        'and keeps its switch, and lists them once they are on again', (
      tester,
    ) async {
      final native = await _pumpApp(tester);
      native.api.listFailure = const ServerMemoriesOffException();

      await native.detailAppeared('personalization-memory');
      expect(memoryRows(native), ['memory-enabled', 'memory-server-off']);

      native.api.listFailure = null;
      await native.detailAppeared('personalization-memory');
      expect(memoryRows(native), ['memory-enabled', 'memory-manage']);
    });

    testWidgets('any other failure ends in an error, and Retry reads the '
        'list again', (tester) async {
      final native = await _pumpApp(tester);
      native.api.listFailure = DioException.connectionError(
        requestOptions: RequestOptions(path: '/api/v1/memories/'),
        reason: 'offline',
      );

      await native.detailAppeared('personalization-memory');
      expect(memoryRows(native), [
        'personalization-memory-error',
        '${nativeDetailRetryPrefix}personalization-memory',
      ]);

      native.api.listFailure = null;
      await native.control('${nativeDetailRetryPrefix}personalization-memory', true);
      expect(memoryRows(native), ['memory-enabled', 'memory-manage']);
    });

    testWidgets('the page loads once the list is read again, as when the '
        'server answers after it was away', (tester) async {
      final native = await _pumpApp(tester);
      for (final page in ['personalization-memory', 'memory-manage']) {
        native.api.listFailure = DioException.connectionError(
          requestOptions: RequestOptions(path: '/api/v1/memories/'),
          reason: 'offline',
        );
        native.container.invalidate(userMemoriesProvider);
        await native.detailAppeared(page);
        List<String> rows() => [
          for (final item in native.items(page)) item.id,
        ];
        expect(rows(), contains('$page-error'));

        // As `UnansweredReads` does.
        native.api.listFailure = null;
        native.container.invalidate(userMemoriesProvider);
        await tester.pumpAndSettle();
        expect(rows(), isNot(contains('$page-error')), reason: page);
      }
    });

    testWidgets('a list that fails while the settings are still read is said '
        'at once, and ends in no unhandled error', (tester) async {
      _MemoryOn.gate = Completer<void>();
      final native = await _pumpApp(tester);
      native.api.listFailure = DioException.connectionError(
        requestOptions: RequestOptions(path: '/api/v1/memories/'),
        reason: 'offline',
      );

      await native.detailAppeared('personalization-memory');
      final said = [
        'personalization-memory-error',
        '${nativeDetailRetryPrefix}personalization-memory',
      ];
      expect(memoryRows(native), said);
      _MemoryOn.gate!.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(memoryRows(native), said);
    });

    testWidgets('settings that could not be read are read again, and the '
        'page loads', (tester) async {
      _MemoryOn.failure = DioException.connectionError(
        requestOptions: RequestOptions(path: '/api/v1/users/user/settings'),
        reason: 'offline',
      );
      final native = await _pumpApp(tester);

      await native.detailAppeared('personalization-memory');
      expect(memoryRows(native), contains('personalization-memory-error'));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(memoryRows(native), ['memory-enabled', 'memory-manage']);
    });
  });

  group('a page of the server\'s settings that cannot be read', () {
    final away = DioException.connectionError(
      requestOptions: RequestOptions(path: '/api/v1/users/user/settings'),
      reason: 'offline',
    );
    for (final page in ['personalization', 'ai-memory', 'system-prompt']) {
      testWidgets('$page says so at once, and loads by itself once the failure '
          'is over, while it is open', (tester) async {
        final native = await _pumpApp(tester);
        _MemoryOn.failure = away;
        native.container.invalidate(personalizationSettingsProvider);

        List<String> rows() => [
          for (final item in native.items(page)) item.id,
        ];
        await native.detailAppeared(page);
        expect(rows(), ['$page-error', '$nativeDetailRetryPrefix$page']);
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(rows(), isNot(contains('$page-error')));

        // Left, it asks nothing more by itself.
        _MemoryOn.down = away;
        addTearDown(() => _MemoryOn.down = null);
        native.container.invalidate(personalizationSettingsProvider);
        await native.detailAppeared(page);
        expect(rows(), contains('$page-error'));
        await native.detailAppeared(NativeSheetRoutes.helpAbout);
        await tester.pump(const Duration(seconds: 1));
        final reads = _MemoryOn.reads;
        await tester.pump(const Duration(minutes: 2));
        expect(_MemoryOn.reads, reads);
      });

      testWidgets('$page drawn by Flutter asks nothing more once it is left', (
        tester,
      ) async {
        final native = await _pumpApp(tester);
        _MemoryOn.down = away;
        addTearDown(() => _MemoryOn.down = null);
        native.container.invalidate(personalizationSettingsProvider);
        // What the page calls as it opens and as it closes. It has no event.
        final pages = native.container.read(nativeSheetHydrationServiceProvider);
        unawaited(pages.openDetail(page));
        await tester.pumpAndSettle();
        pages.stopFollowing(page);

        final (reads, drawn) = (_MemoryOn.reads, native.patches.length);
        await tester.pump(const Duration(seconds: 3));
        expect(_MemoryOn.reads, reads);
        _MemoryOn.down = null;
        native.container.invalidate(personalizationSettingsProvider);
        await native.container.read(personalizationSettingsProvider.future);
        await tester.pumpAndSettle();
        expect(native.patches, hasLength(drawn));
      });

      testWidgets('$page says so, and Retry loads it now', (tester) async {
        final native = await _pumpApp(tester);
        _MemoryOn.down = away;
        addTearDown(() => _MemoryOn.down = null);
        native.container.invalidate(personalizationSettingsProvider);
        List<String> rows() => [
          for (final item in native.items(page)) item.id,
        ];

        await native.detailAppeared(page);
        // Between two tries.
        await tester.pump(const Duration(seconds: 3));
        expect(rows(), ['$page-error', '$nativeDetailRetryPrefix$page']);

        _MemoryOn.down = null;
        await native.control('$nativeDetailRetryPrefix$page', true);
        expect(rows(), isNot(contains('$page-error')));
      });
    }

    testWidgets('a look the device refuses is told, and the last one shown, and '
        'a switch it refuses is told, too', (tester) async {
      final native = await _pumpApp(tester);
      final storage = native.container.read(optimizedStorageServiceProvider);
      when(() => storage.setThemeMode(any()))
          .thenAnswer((_) async => throw StateError('full'));
      final drawn = native.patches.length;
      await native.control('theme-light', 'dark');
      expect(native.container.read(appThemeModeProvider), ThemeMode.system);
      expect(find.text(AppLocalizationsEn().errorMessage), findsOneWidget);
      expect(native.patches.length, greaterThan(drawn));
      await tester.pumpAndSettle(const Duration(seconds: 5));
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, _, _) async => false,
      );
      await native.control('voice-hold-to-talk', true);
      expect(find.text(AppLocalizationsEn().errorMessage), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('Retry holds up no other change while it reads', (
      tester,
    ) async {
      final native = await _pumpApp(tester);
      final gate = _MemoryOn.gate = Completer<void>();
      addTearDown(() => _MemoryOn.gate = null);
      native.container.invalidate(personalizationSettingsProvider);

      await native.control('${nativeDetailRetryPrefix}ai-memory', true);
      expect(
        native.container.read(settingsControllerProvider).changesUnderWay,
        isFalse,
      );
      gate.complete();
      await tester.pumpAndSettle();
      expect(native.items('ai-memory'), isNotEmpty);
    });

    testWidgets('a change waits until its turn has come', (tester) async {
      final native = await _pumpApp(tester);
      final controller = native.container.read(settingsControllerProvider);
      final sent = <int>[];
      for (final id in ['first', 'second']) {
        controller.handle(NativeSheetControlChanged(id: id, value: 'text'));
        sent.add(controller.controlsQueued);
      }
      expect(sent.map(controller.controlWaits), [true, true]);
      await tester.pumpAndSettle();
      expect(sent.map(controller.controlWaits), [false, false]);
    });

    testWidgets('models that fail while the settings are still read are said '
        'at once', (tester) async {
      final native = await _pumpApp(tester);
      _MemoryOn.gate = Completer<void>();
      _NoModels.down = away;
      addTearDown(() => _NoModels.down = null);
      native.container
        ..invalidate(personalizationSettingsProvider)
        ..invalidate(modelsProvider);

      await native.detailAppeared('personalization');
      List<String> rows() => [
        for (final item in native.items('personalization')) item.id,
      ];
      expect(rows(), contains('personalization-error'));

      _MemoryOn.gate!.complete();
      await tester.pumpAndSettle();
      expect(rows(), contains('personalization-error'));

      // The model list has repeats of its own.
      _NoModels.down = null;
      native.container.invalidate(modelsProvider);
      await tester.pumpAndSettle();
      expect(rows(), isNot(contains('personalization-error')));
    });

    testWidgets('settings that come right behind the failure load the page', (
      tester,
    ) async {
      final native = await _pumpApp(tester);
      _MemoryOn.down = away;
      addTearDown(() => _MemoryOn.down = null);
      var came = false;
      // Heard before the page hears of the failure, and there before the page
      // has taken it in.
      native.container.listen(personalizationSettingsProvider, (_, next) {
        if (!next.hasError || came) return;
        came = true;
        scheduleMicrotask(
          (native.container.read(personalizationSettingsProvider.notifier)
                  as _MemoryOn)
              .arrive,
        );
      });
      native.container.invalidate(personalizationSettingsProvider);

      await native.detailAppeared('system-prompt');
      expect(came, isTrue);
      expect(
        native.items('system-prompt').map((item) => item.id),
        isNot(contains('system-prompt-error')),
      );
    });

    testWidgets('one failing beside another is said once', (tester) async {
      final native = await _pumpApp(tester);
      _MemoryOn.down = _NoModels.down = away;
      addTearDown(() => _MemoryOn.down = _NoModels.down = null);
      native.container
        ..invalidate(personalizationSettingsProvider)
        ..invalidate(modelsProvider);

      await native.detailAppeared('personalization');
      await tester.pump(const Duration(minutes: 2));
      await tester.pumpAndSettle(const Duration(seconds: 10));
      expect(tester.takeException(), isNull);
      expect(native.items('personalization').map((item) => item.id), [
        'personalization-error',
        '${nativeDetailRetryPrefix}personalization',
      ]);
    });

    for (final page in ['system-prompt', 'personalization-memory']) {
      testWidgets('$page says so of a read that is about to be tried again, and '
          'asks no other', (tester) async {
        final native = await _pumpApp(tester);
        _MemoryOn.failure = away;
        native.container.invalidate(personalizationSettingsProvider);
        // Read for something else, which has gone since.
        final elsewhere = native.container.listen(
          personalizationSettingsProvider,
          (_, _) {},
        );
        await tester.pump();
        expect(
          native.container.read(personalizationSettingsProvider).retrying,
          isTrue,
        );
        elsewhere.close();
        _MemoryOn.reads = 0;

        await native.detailAppeared(page);
        await tester.pump();
        expect(_MemoryOn.reads, 0);
        expect(
          native.items(page).map((item) => item.id),
          contains('$page-error'),
        );
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(_MemoryOn.reads, 1);
        expect(
          native.items(page).map((item) => item.id),
          isNot(contains('$page-error')),
        );
      });
    }
  });

  group('memory permission', () {
    testWidgets('a denied account is offered no Memory row and no editor', (
      tester,
    ) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');
      native.api.permissions = const {
        'features': {'memories': false},
      };
      await native.container.read(userPermissionsRereadsProvider).changed();

      await native.detailAppeared('ai-memory');
      expect(
        native.items('ai-memory').map((item) => item.id),
        isNot(contains('personalization-memory')),
      );

      await native.control(nativeMemoryNewContentId, 'denied');
      await native.control(nativeMemoryNewSaveId, true);
      await native.control('memory-add-content', 'denied');
      await native.control('memory-save:m1', 'denied');
      await native.control('memory-delete:m1', true);

      expect(native.api.adds, isEmpty);
      expect(native.api.updates, isEmpty);
      expect(native.api.deleted, isEmpty);
    });
  });

  group('account switch', () {
    testWidgets('a list left open cannot change the next account\'s '
        'memories', (tester) async {
      final native = await _pumpApp(tester, advanced: true);
      await native.detailAppeared('memory-manage');

      native.switchAccount();
      await tester.pumpAndSettle();
      await native.control(nativeMemoryNewContentId, 'from account A');
      await native.control(nativeMemoryNewSaveId, true);
      await native.control('memory-type:m1', 'user');
      await native.control('memory-add-content', 'from account A');
      await native.control('memory-save:m1', 'from account A');
      await native.control('memory-delete:m1', true);
      await native.control('memory-clear-all', true);

      expect(native.api.adds, isEmpty);
      expect(native.api.updates, isEmpty);
      expect(native.api.deleted, isEmpty);

      // The pages stay open with what was typed, and say why.
      final changed = AppLocalizationsEn().personalizationMemoryAccountChanged;
      final add = native.items('memory-add');
      expect(add.first.title, changed);
      expect(
        add.singleWhere((row) => row.id == 'memory-add-content').value,
        'from account A',
      );
      expect(native.items('memory-edit:m1').first.title, changed);
      expect(
        native.container.read(settingsPagesProvider).closeRequests.keys,
        isNot(anyOf(contains('memory-add'), contains('memory-edit:m1'))),
      );

      // The next account's own list works.
      await native.detailAppeared('memory-manage');
      await native.control('memory-add-content', 'from account B');
      expect(native.api.adds.map((write) => write.content), ['from account B']);
    });
  });
}
