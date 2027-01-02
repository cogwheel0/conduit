import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/composer_notice_area.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => List.generate(
    20,
    (i) => ChatMessage(
      id: 'panel-$i',
      role: i.isEven ? 'user' : 'assistant',
      content: i.isEven ? 'How should I fold panel $i?' : 'Fold the blue strip along its center seam. Align both corners, then press the fold flat. Keep the lower edge level with the board.',
      timestamp: DateTime.utc(2026, 10, 1, 0, i),
      model: 'fixture-model',
    ),
  );
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'fixture-model', name: 'Fixture model'),
  ];
}

class _SelectedModel extends SelectedModel {
  @override
  Model? build() => const Model(id: 'fixture-model', name: 'Fixture model');
}

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

class _Speech extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Connectivity extends Fake implements ConnectivityService {
  @override
  Stream<ConnectivityStatus> get statusStream => const Stream.empty();
  @override
  ConnectivityStatus get currentStatus => ConnectivityStatus.online;
  @override
  bool get isOnline => true;
  @override
  bool get isAppForeground => true;
  @override
  int get lastLatencyMs => 0;
}

class _Voice extends ChatVoiceModeController {
  _Voice(this.active);
  final bool active;
  @override
  ChatVoiceModeSnapshot build() => ChatVoiceModeSnapshot(
    phase: active ? ChatVoiceModePhase.listening : ChatVoiceModePhase.idle,
    isCollapsed: true,
  );
}

/// The chat page on [platform], over messages that fill it.
Future<ProviderContainer> pumpPage(
  WidgetTester tester,
  TargetPlatform platform, {
  Size size = const Size(400, 800),
  bool activeVoice = false,
  List<Override> overrides = const [],
}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    PlatformUiCapabilities.debugPlatformOverride = platform;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(
          ApiService(
            serverConfig: const ServerConfig(
              id: 'spacing',
              name: 'Example server',
              url: 'https://spacing.example.test',
            ),
            workerManager: WorkerManager(),
          ),
        ),
        appDatabaseProvider.overrideWith((ref) => null),
        connectivityServiceProvider.overrideWithValue(_Connectivity()),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_SelectedModel.new),
        chatMessagesProvider.overrideWith(_Messages.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        isChatStreamingProvider.overrideWith((ref) => false),
        conversationsProvider.overrideWith(_Conversations.new),
        modelsProvider.overrideWith(_Models.new),
        foldersProvider.overrideWith(_Folders.new),
        toolsListProvider.overrideWith(_Tools.new),
        textToSpeechControllerProvider.overrideWith(_Speech.new),
        chatVoiceModeControllerProvider.overrideWith(
          () => _Voice(activeVoice),
        ),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    addTearDown(() async => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat)
              .copyWith(platform: platform),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
  return container;
}

void main() {
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final (name, size, keyboard) in [
      ('a low window', const Size(400, 420), 0.0),
      ('the keyboard up', const Size(400, 800), 340.0),
    ]) {
      testWidgets('a large notice instead of the message box scrolls to its '
          'buttons, below the bar, with $name on ${platform.name}', (
        tester,
      ) async {
        tester.platformDispatcher.textScaleFactorTestValue = 3.1;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final container = await pumpPage(tester, platform, size: size);
        container
            .read(hermesReadOnlySessionsProvider.notifier)
            .mark('pier', source: 'cli');
        container.read(activeConversationProvider.notifier).set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_pier',
              title: 'Harbour notes',
              createdAt: DateTime.utc(2026, 10),
              updatedAt: DateTime.utc(2026, 10),
              metadata: const {'hermesSessionId': 'pier'},
            ),
          ),
        );
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        final area = tester.getRect(
          find.descendant(
            of: find.byType(ComposerNoticeArea),
            matching: find.byType(Scrollable),
          ),
        );
        expect(area.top, greaterThanOrEqualTo(44 * 1.5));
        expect(area.bottom, lessThanOrEqualTo(size.height - keyboard));
        for (final key in ['hermes-continue-in-copy', 'hermes-continue-here']) {
          final button = find.byKey(ValueKey<String>(key));
          await tester.ensureVisible(button);
          await tester.pump();
          expect(button.hitTestable(), findsOneWidget, reason: key);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final activeVoice in [false, true]) {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      testWidgets(
        'latest response stays close to the composer on ${platform.name} with voice $activeVoice',
        (tester) async {
          await pumpPage(tester, platform, activeVoice: activeVoice);
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<ModernChatInput>(find.byType(ModernChatInput))
                .managesSystemKeyboardInset,
            platform == TargetPlatform.android,
          );
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();

          Future<void> expectGap() async {
            final timeline = tester.widget<ChatTimelineViewport>(
              find.byType(ChatTimelineViewport),
            );
            expect(timeline.controller.hasRealContentOverflow, isTrue);
            timeline.controller.jumpToLatest();
            await tester.pumpAndSettle();
            final last = find.byWidgetPredicate(
              (w) => w is AssistantMessageWidget && w.message.id == 'panel-19',
            );
            final actions = find.descendant(
              of: last,
              matching: find.byKey(const ValueKey('actions')),
            );
            final composer = find.byKey(
              const ValueKey('composer-native-shell'),
            );
            final gap =
                tester.getTopLeft(composer).dy -
                tester.getBottomLeft(actions).dy;
            if (activeVoice) {
              final pill = find.byKey(
                const ValueKey('voice-overlay-collapsed'),
              );
              expect(
                tester.getTopLeft(pill).dy - tester.getBottomLeft(actions).dy,
                greaterThanOrEqualTo(8),
              );
            } else {
              expect(
                gap,
                closeTo(16, 1),
                reason: 'Only the response margin should separate actions and the visible composer.',
              );
            }
            expect(tester.takeException(), isNull);
          }

          await expectGap();
          tester.view.viewInsets = const FakeViewPadding(bottom: 300);
          await tester.enterText(
            find.byType(EditableText),
            'Fold the next panel.\nAlign the corners.\nPress along the seam.\nKeep the edge straight.',
          );
          await tester.pumpAndSettle();
          await expectGap();
        },
      );
    }
  }
}
