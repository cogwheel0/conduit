// The voice-mode controller's own tests moved to conduit_core with it
// (packages/conduit_core/test/features/chat/voice_mode/). What stays here
// is the launcher, which owns navigation into the chat.
import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, annotateConversationStorage;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit/features/chat/voice_mode/voice_mode_error_text.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:flutter/widgets.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit_core/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../../../support/attached_router.dart';
import '../../../support/fake_time.dart';

const _model = Model(id: 'test-model', name: 'Test Model');
const _fallbackModel = Model(id: 'fallback-model', name: 'Fallback Model');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // On fake time: with no router attached, each launch waits out its
  // navigation delay.
  fakeTimeTest('launcher starts voice mode for signed-out Hermes', () async {
    final input = _FakeVoiceInput();
    final audioSession = _FakeAudioSession();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
        hermesConfigProvider.overrideWith(
          () => _FixedHermesConfig(_usableHermesConfig),
        ),
        hermesSecretsLoadingProvider.overrideWith(_SettledHermesSecrets.new),
        socketServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(input),
        voiceAudioSessionProvider.overrideWithValue(audioSession),
      ],
    );
    addTearDown(container.dispose);

    // Dictation holding the microphone is said for this attempt.
    final ownership = container.read(recorderOwnershipProvider);
    final dictation = Object();
    ownership.acquire(RecorderUse.dictation, dictation);
    await expectLater(
      container
          .read(voiceCallLauncherProvider)
          .launch(startNewConversation: false),
      throwsA(
        isA<VoiceCallStartException>().having(
          (error) => error.kind,
          'kind',
          ChatVoiceModeError.inputUnavailable,
        ),
      ),
    );
    ownership.release(dictation);

    await container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: false);

    check(input.beginCalls).equals(1);
    check(audioSession.listeningCalls).equals(1);
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.listening);
    await container.read(chatVoiceModeControllerProvider.notifier).stop();
  });

  // Widgets, quick actions, Siri, CarPlay and Android's assistant all start a
  // call this way. It sends what it hears, with the pages and notes over the
  // message box, while that is out of sight.
  // What it says takes nothing of that draft (`other_model_files_test.dart`).
  fakeTimeTest('a call from outside leaves what was added to a draft in New '
      'Chat', () async {
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWith(() => _SeededSelectedModel(_model)),
        socketServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(_FakeVoiceInput()),
        voiceAudioSessionProvider.overrideWithValue(_FakeAudioSession()),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'packing', displayName: 'Packing list');

    await container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: true);

    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.listening);
    check(container.read(contextAttachmentsProvider)).length.equals(1);
    await container.read(chatVoiceModeControllerProvider.notifier).stop();
  });

  test('launcher retains the model admitted before startup', () async {
    final controller = _RecordingVoiceStartController();
    late ProviderContainer container;
    final socket = _SelectionChangingSocketService(() {
      container
          .read(selectedModelProvider.notifier)
          .set(_fallbackModel, allowHidden: true);
    });
    container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWith(() => _SeededSelectedModel(_model)),
        socketServiceProvider.overrideWithValue(socket),
        chatVoiceModeControllerProvider.overrideWith(() => controller),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(socket.dispose);

    await container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: true);

    check(container.read(selectedModelProvider)).identicalTo(_fallbackModel);
    check(controller.admittedModels.single).identicalTo(_model);
    check(controller.startedByStartNewConversation.single).isTrue();
    check(controller.accounts).isNotNull();
    // A call from a widget or shortcut shows over a phone's open sidebar.
    check(container.read(sidebarOverlayDismissRequestProvider)).equals(1);
  });

  testWidgets('a call closes a page opened over the chat', (tester) async {
    final router = GoRouter(
      initialLocation: Routes.chat,
      routes: [
        for (final path in [Routes.chat, Routes.profile])
          GoRoute(path: path, builder: (_, _) => const SizedBox()),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    await tester.pumpWidget(
      WidgetsApp.router(routerConfig: router, color: const Color(0xFF000000)),
    );
    unawaited(router.push<void>(Routes.profile));
    await tester.pumpAndSettle();
    final controller = _RecordingVoiceStartController();
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWith(() => _SeededSelectedModel(_model)),
        socketServiceProvider.overrideWithValue(null),
        chatVoiceModeControllerProvider.overrideWith(() => controller),
      ],
    );
    addTearDown(container.dispose);

    final launched = container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: true);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    await launched;

    check(controller.admittedModels).length.equals(1);
    check(NavigationService.topMatchedLocation).equals(Routes.chat);
  });

  test('launcher refuses a LibreChat chat\'s call in the app\'s words, not '
      'with a request to sign in', () async {
    final libreChatModel = libreChatCatalog(
      startupConfig: const <String, dynamic>{},
      endpoints: const <String, dynamic>{
        'Sample': <String, dynamic>{'order': 0},
      },
      models: const <String, List<String>>{
        'Sample': <String>['sample-model'],
      },
    ).single;
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(libreChatModel),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final l10n = lookupAppLocalizations(const Locale('de'));

    Object? refusal;
    try {
      await container
          .read(voiceCallLauncherProvider)
          .launch(startNewConversation: false);
    } catch (error) {
      refusal = error;
    }

    check(refusal).isA<VoiceCallStartException>();
    final error = refusal! as VoiceCallStartException;
    check(voiceCallStartErrorText(l10n, error))
        .equals(l10n.voiceCallLibreChatUnavailable);
  });

  test('launcher refuses a call in an open LibreChat chat whose selection '
      'still holds another model', () async {
    // Reopened after its saved model went away, the chat keeps the model
    // chosen before: here an Open WebUI one, signed in.
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(_model),
        socketServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(_OpenLibreChatChat.new),
      ],
    );
    addTearDown(container.dispose);
    final l10n = lookupAppLocalizations(const Locale('de'));

    Object? refusal;
    try {
      await container
          .read(voiceCallLauncherProvider)
          .launch(startNewConversation: false);
    } catch (error) {
      refusal = error;
    }

    check(refusal).isA<VoiceCallStartException>();
    final error = refusal! as VoiceCallStartException;
    check(voiceCallStartErrorText(l10n, error))
        .equals(l10n.voiceCallLibreChatUnavailable);
  });

  test('launcher refuses a call when a LibreChat chat opens while it '
      'waits', () async {
    // The socket's connection is read after the eligibility wait, before
    // navigation: the open chat changes there.
    final controller = _RecordingVoiceStartController();
    late ProviderContainer container;
    final socket = _SelectionChangingSocketService(() {
      container.read(activeConversationProvider.notifier).set(_libreChatChat());
    });
    container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWithValue(_model),
        socketServiceProvider.overrideWithValue(socket),
        chatVoiceModeControllerProvider.overrideWith(() => controller),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(socket.dispose);

    await expectLater(
      container
          .read(voiceCallLauncherProvider)
          .launch(startNewConversation: false),
      throwsA(isA<VoiceCallStartException>()),
    );
    check(controller.startedByStartNewConversation).isEmpty();
  });

  test('a call that starts a new chat is not refused for the LibreChat chat '
      'left open', () async {
    // Quick actions, the home widget, Siri and the Android assistant start
    // a new chat on the selected model.
    final controller = _RecordingVoiceStartController();
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWithValue(_model),
        socketServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(_OpenLibreChatChat.new),
        chatVoiceModeControllerProvider.overrideWith(() => controller),
      ],
    );
    addTearDown(container.dispose);

    await container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: true);

    check(controller.startedByStartNewConversation.single).isTrue();
  });

  test('a call ended while it starts is no failure to start', () async {
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(_model),
        socketServiceProvider.overrideWithValue(null),
        chatVoiceModeControllerProvider.overrideWith(
          _CancelledVoiceStartController.new,
        ),
      ],
    );
    addTearDown(container.dispose);

    await container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: false);
  });

  test('launcher propagates controller-side start failure', () async {
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(_model),
        socketServiceProvider.overrideWithValue(null),
        chatVoiceModeControllerProvider.overrideWith(
          _RejectedVoiceStartController.new,
        ),
      ],
    );
    addTearDown(container.dispose);

    await expectLater(
      container
          .read(voiceCallLauncherProvider)
          .launch(startNewConversation: false),
      throwsA(
        isA<VoiceCallStartException>()
            .having(
              (error) => error.message,
              'message',
              'Rejected test voice start.',
            )
            .having((error) => error.kind, 'kind', isNull),
      ),
    );
  });
}

const _usableHermesConfig = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example/v1',
  apiKey: 'hermes-key',
);

class _FixedHermesConfig extends HermesConfigController {
  _FixedHermesConfig(this._config);

  final HermesConfig _config;

  @override
  HermesConfig build() => _config;
}

class _SeededSelectedModel extends SelectedModel {
  _SeededSelectedModel(this._model);

  final Model _model;

  @override
  Model build() => _model;
}

class _SettledHermesSecrets extends HermesSecretsLoading {
  @override
  bool build() => false;
}

class _CancelledVoiceStartController extends ChatVoiceModeController {
  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  @override
  Future<ChatVoiceModeStartResult> start({
    required bool startNewConversation,
    bool Function()? shouldStart,
    void Function()? onAdmitted,
    Model? admittedModel,
    ChatAccounts? accounts,
    bool? temporary,
    Object? agreed,
    bool holdToTalk = false,
    bool oneAnswer = false,
  }) async => ChatVoiceModeStartResult.cancelled;
}

class _RejectedVoiceStartController extends ChatVoiceModeController {
  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  @override
  Future<ChatVoiceModeStartResult> start({
    required bool startNewConversation,
    bool Function()? shouldStart,
    void Function()? onAdmitted,
    Model? admittedModel,
    ChatAccounts? accounts,
    bool? temporary,
    Object? agreed,
    bool holdToTalk = false,
    bool oneAnswer = false,
  }) async {
    state = const ChatVoiceModeSnapshot(
      phase: ChatVoiceModePhase.error,
      errorMessage: 'Rejected test voice start.',
    );
    return ChatVoiceModeStartResult.failed;
  }
}

class _RecordingVoiceStartController extends ChatVoiceModeController {
  final admittedModels = <Model?>[];
  ChatAccounts? accounts;
  final startedByStartNewConversation = <bool>[];

  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  @override
  Future<ChatVoiceModeStartResult> start({
    required bool startNewConversation,
    bool Function()? shouldStart,
    void Function()? onAdmitted,
    Model? admittedModel,
    ChatAccounts? accounts,
    bool? temporary,
    Object? agreed,
    bool holdToTalk = false,
    bool oneAnswer = false,
  }) async {
    this.accounts = accounts;
    admittedModels.add(admittedModel);
    startedByStartNewConversation.add(startNewConversation);
    state = const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.listening);
    return ChatVoiceModeStartResult.started;
  }
}

class _SelectionChangingSocketService extends SocketService {
  _SelectionChangingSocketService(this._onConnectionRead)
    : super(
        serverConfig: const ServerConfig(
          id: 'selection-changing',
          name: 'Selection changing',
          url: 'https://example.com',
        ),
      );

  final void Function() _onConnectionRead;
  bool _selectionChanged = false;

  @override
  bool get isConnected {
    if (!_selectionChanged) {
      _selectionChanged = true;
      _onConnectionRead();
    }
    return true;
  }
}

/// Listens once and never hears anything: enough for the launcher to reach
/// the listening phase.
class _FakeVoiceInput extends UnavailableVoiceModeInput {
  int beginCalls = 0;

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async => true;

  @override
  Future<bool> checkPermissions() async => true;

  @override
  Future<Stream<VoiceTranscriptEvent>> beginListeningEvents({
    bool iosAudioSessionManagedExternally = false,
  }) async {
    beginCalls += 1;
    return StreamController<VoiceTranscriptEvent>.broadcast().stream;
  }
}

class _FakeAudioSession extends NoVoiceAudioSession {
  int listeningCalls = 0;

  @override
  Future<void> configureForListening() async {
    listeningCalls += 1;
  }
}

/// A LibreChat chat is the one open.
final class _OpenLibreChatChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => _libreChatChat();
}

Conversation _libreChatChat() => annotateConversationStorage(
  Conversation(
    id: 'librechat-chat',
    title: 'Seed order',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
  ChatStorageKind.libreChat,
);
