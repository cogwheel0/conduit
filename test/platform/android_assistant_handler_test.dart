import 'dart:async';
import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/features/navigation/widgets/drawer_shell_page.dart';
import 'package:conduit/platform/android_assistant_handler.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/sidebar_layout_contract.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/attached_router.dart';

const _codec = StandardMethodCodec();
const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');
const _model = Model(id: 'model-a', name: 'Model A');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });

  tearDown(() {
    AndroidAssistantHandler.platform.setMethodCallHandler(null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAssistantHandler.platform, null);
    PreferencesStore.debugReset();
  });

  testWidgets('a new chat from the assistant closes Settings over chat', (
    tester,
  ) async {
    final resets = <int>[];
    final container = await _pumpApp(tester, resets: resets);
    container.read(androidAssistantProvider);
    unawaited(NavigationService.pushTo(Routes.profile));
    await tester.pumpAndSettle();
    // The router reports the page under a pushed one, so Settings over chat
    // reads as chat.
    expect(NavigationService.currentRoute, Routes.chat);
    expect(find.text('Settings'), findsOneWidget);

    await _invokeAssistant(tester, const MethodCall('startNewChat'));

    expect(find.text('Settings'), findsNothing);
    expect(find.text('Chat'), findsOneWidget);
    expect(resets, hasLength(1));
    expect(container.read(sidebarOverlayDismissRequestProvider), 1);
    expect(container.read(inputFocusTriggerProvider), 0);
  });

  testWidgets('the overlay text box opens the new chat ready to type', (
    tester,
  ) async {
    final container = await _pumpApp(tester);
    container.read(androidAssistantProvider);
    // Opening the sidebar turns composer autofocus off.
    container.read(composerAutofocusEnabledProvider.notifier).set(false);

    await _invokeAssistant(
      tester,
      const MethodCall('startNewChat', {'focusComposer': true}),
    );

    expect(container.read(composerAutofocusEnabledProvider), isTrue);
    expect(container.read(inputFocusTriggerProvider), 1);
  });

  testWidgets('a voice call asked for before Dart listened still starts', (
    tester,
  ) async {
    final launches = <bool>[];
    final container = await _pumpApp(
      tester,
      pendingAction: const {'method': 'startVoiceCall', 'arguments': null},
      launcher: (ref) => _RecordingVoiceCallLauncher(ref, launches),
    );

    container.read(androidAssistantProvider);
    await tester.pumpAndSettle();

    expect(launches, [isTrue]);
  });

  testWidgets('a cold-start voice call waits until chat is ready', (
    tester,
  ) async {
    final launches = <bool>[];
    final container = await _pumpApp(
      tester,
      pendingAction: const {'method': 'startVoiceCall', 'arguments': null},
      launcher: (ref) => _RecordingVoiceCallLauncher(ref, launches),
    );
    // Still signing in, as on a cold start.
    container.read(_chatReady.notifier).set(false);

    container.read(androidAssistantProvider);
    await tester.pump(const Duration(seconds: 2));
    expect(launches, isEmpty);

    container.read(_chatReady.notifier).set(true);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(launches, [isTrue]);
  });

  testWidgets('a call does not start over what was asked for while it waited', (
    tester,
  ) async {
    final launches = <bool>[];
    final container = await _pumpApp(
      tester,
      pendingAction: const {'method': 'startVoiceCall', 'arguments': null},
      launcher: (ref) => _RecordingVoiceCallLauncher(ref, launches),
    );
    container.read(_chatReady.notifier).set(false);
    container.read(androidAssistantProvider);
    await tester.pump(const Duration(seconds: 1));
    container.read(frontRequestsProvider).ask();
    container.read(_chatReady.notifier).set(true);
    await tester.pump(const Duration(seconds: 1));
    expect(launches, isEmpty);
  });

  testWidgets('a call that fails after something newer came leaves the page', (
    tester,
  ) async {
    for (final newer in [false, true]) {
      final container = await _pumpApp(
        tester,
        launcher: (ref) => _FailingCall(ref, newer: newer),
      );
      container.read(androidAssistantProvider);
      NavigationService.router.go(Routes.profile);
      await tester.pumpAndSettle();
      await _invokeAssistant(tester, const MethodCall('startVoiceCall'));
      expect(
        NavigationService.currentRoute,
        newer ? Routes.profile : Routes.chat,
      );
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a chat opened while the assistant waits for the app stays', (
    tester,
  ) async {
    final resets = <int>[];
    final container = await _pumpApp(tester, resets: resets);
    container.read(androidAssistantProvider);
    final chat = withChatStorageProvenance(
      Conversation(
        id: 'direct-local:1',
        title: 'Harbour',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
      ChatStorageKind.directLocal,
    );
    final conversations = container.read(activeConversationProvider.notifier);
    for (final opens in [true, false]) {
      container.read(_chatReady.notifier).set(false);
      if (!opens) conversations.set(chat);
      unawaited(
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              AndroidAssistantHandler.platform.name,
              _codec.encodeMethodCall(const MethodCall('startNewChat')),
              (_) {},
            ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(resets, isEmpty);
      container.read(conversationSelectionProvider.notifier).cancel();
      // A sign-in puts the open chat away, which is no choice of the user's.
      opens ? conversations.set(chat) : conversations.clear();
      container.read(_chatReady.notifier).set(true);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(resets, hasLength(opens ? 0 : 1));
    }
  });

  testWidgets('the sidebar closes when asked to, from outside the drawer', (
    tester,
  ) async {
    final drawer = _RecordingDrawer();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MediaQuery(
          data: const MediaQueryData(size: Size(390, 844)),
          child: SidebarDrawerControllerScope(
            controller: drawer,
            child: const SidebarOverlayDismissListener(
              child: SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );

    container.read(sidebarOverlayDismissRequestProvider.notifier).request();
    await tester.pump();

    expect(drawer.closeCalls, 1);
  });

  group('an assistant screenshot', () {
    late Directory root;
    late Directory cache;
    late Directory files;

    setUp(() {
      root = Directory.systemTemp.createTempSync('assistant-screenshot-');
      cache = Directory(path.join(root.path, 'cache'))..createSync();
      files = Directory(path.join(root.path, 'files'))..createSync();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pathProvider, (call) async {
            if (call.method == 'getTemporaryDirectory') return cache.path;
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pathProvider, null);
      root.deleteSync(recursive: true);
    });

    Future<({List<int> resets, List<String> uploads, List<String> attached})>
    analyze(WidgetTester tester, String screenshotPath) async {
      final resets = <int>[];
      final uploads = <String>[];
      final container = await _pumpApp(
        tester,
        resets: resets,
        overrides: [
          fileAttachmentServiceProvider.overrideWithValue(Object()),
          mediaUploadControllerProvider.overrideWith(
            (ref) => _RecordingUploads(ref, uploads),
          ),
        ],
      );
      container.read(androidAssistantProvider);

      await _invokeAssistant(
        tester,
        MethodCall('analyzeScreenshot', screenshotPath),
      );

      return (
        resets: resets,
        uploads: uploads,
        attached: [
          for (final file in container.read(attachedFilesProvider))
            file.file.path,
        ],
      );
    }

    testWidgets('the assistant session cached is attached and uploaded', (
      tester,
    ) async {
      final screenshot = File(
        path.join(cache.path, 'assistant_screenshot_1.png'),
      )..writeAsBytesSync([1, 2, 3]);
      final resolved = screenshot.resolveSymbolicLinksSync();

      final result = await analyze(tester, screenshot.path);

      expect(result.resets, hasLength(1));
      expect(result.attached, [resolved]);
      expect(result.uploads, [resolved]);
    });

    testWidgets('from anywhere but the cache is dropped', (tester) async {
      final elsewhere = File(
        path.join(files.path, 'assistant_screenshot_1.png'),
      )..writeAsBytesSync([1, 2, 3]);
      Directory(path.join(cache.path, 'nested')).createSync();
      File(path.join(cache.path, 'nested', 'assistant_screenshot_1.png'))
          .writeAsBytesSync([1, 2, 3]);
      File(path.join(cache.path, 'app.db')).writeAsBytesSync([1, 2, 3]);
      final link = Link(path.join(cache.path, 'assistant_screenshot_link.png'))
        ..createSync(elsewhere.path);

      for (final screenshotPath in [
        elsewhere.path,
        path.join(cache.path, '..', 'files', 'assistant_screenshot_1.png'),
        path.join(cache.path, 'nested', 'assistant_screenshot_1.png'),
        path.join(cache.path, 'app.db'),
        link.path,
        path.join(cache.path, 'assistant_screenshot_missing.png'),
      ]) {
        final result = await analyze(tester, screenshotPath);

        expect(result.resets, isEmpty, reason: screenshotPath);
        expect(result.attached, isEmpty, reason: screenshotPath);
        expect(result.uploads, isEmpty, reason: screenshotPath);
      }
    });
  });
}

Future<ProviderContainer> _pumpApp(
  WidgetTester tester, {
  List<int>? resets,
  Map<String, Object?>? pendingAction,
  VoiceCallLauncher Function(Ref ref)? launcher,
  List<Override> overrides = const [],
}) async {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(AndroidAssistantHandler.platform, (call) async {
        if (call.method == 'takePendingAction') return pendingAction;
        return null;
      });
  final router = GoRouter(
    navigatorKey: NavigationService.navigatorKey,
    initialLocation: Routes.chat,
    routes: [
      GoRoute(
        path: Routes.chat,
        builder: (_, _) => const Scaffold(body: Text('Chat')),
      ),
      GoRoute(
        path: Routes.profile,
        builder: (_, _) => const Scaffold(body: Text('Settings')),
      ),
    ],
  );
  attachRouterForTest(router);
  addTearDown(router.dispose);
  final container = ProviderContainer(
    overrides: [
      chatEntryReadyProvider.overrideWith((ref) => ref.watch(_chatReady)),
      authNavigationStateProvider.overrideWith(
        (ref) => ref.watch(_chatReady)
            ? AuthNavigationState.authenticated
            : AuthNavigationState.loading,
      ),
      selectedModelProvider.overrideWithValue(_model),
      attachedFilesProvider.overrideWith(
        () => AttachedFilesNotifier(followsChats: false),
      ),
      // The real reset needs the app's storage, which this rig doesn't have.
      androidAssistantProvider.overrideWith(
        (ref) => AndroidAssistantHandler(
          ref,
          resetChat: (_, {required brings}) => resets?.add(resets.length),
        ),
      ),
      if (launcher != null) voiceCallLauncherProvider.overrideWith(launcher),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(routerConfig: router),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

Future<void> _invokeAssistant(WidgetTester tester, MethodCall call) async {
  await tester.runAsync(() async {
    final completer = Completer<ByteData?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          AndroidAssistantHandler.platform.name,
          _codec.encodeMethodCall(call),
          completer.complete,
        );
    await completer.future;
  });
  await tester.pumpAndSettle();
}

final _chatReady = NotifierProvider<_ChatReady, bool>(_ChatReady.new);

class _ChatReady extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool ready) => state = ready;
}

final class _RecordingVoiceCallLauncher extends VoiceCallLauncher {
  _RecordingVoiceCallLauncher(super.ref, this.launches);

  final List<bool> launches;

  @override
  Future<void> launch({
    required bool startNewConversation,
    Object? agreed,
    Object? asked,
    bool byAssistant = false,
  }) async {
    launches.add(startNewConversation);
  }
}

/// A call that fails, once something [newer] was asked for.
final class _FailingCall extends VoiceCallLauncher {
  _FailingCall(this._ref, {required this.newer}) : super(_ref);

  final Ref _ref;
  final bool newer;

  @override
  Future<void> launch({
    required bool startNewConversation,
    Object? agreed,
    Object? asked,
    bool byAssistant = false,
  }) async {
    if (newer) _ref.read(frontRequestsProvider).ask();
    throw StateError('No microphone.');
  }
}

final class _RecordingUploads extends MediaUploadController {
  _RecordingUploads(super.ref, this.uploads);

  final List<String> uploads;

  @override
  Future<void> upload({
    required String filePath,
    required String fileName,
    int? fileSize,
    String? mimeType,
    String? checksum,
  }) async {
    uploads.add(filePath);
  }
}

final class _RecordingDrawer implements SidebarDrawerController {
  var closeCalls = 0;

  @override
  bool get isOpen => true;

  @override
  void open({double velocity = 0.0}) {}

  @override
  void close({double velocity = 0.0}) => closeCalls++;

  @override
  void closeThen(VoidCallback action) => action();

  @override
  void toggle() {}
}
