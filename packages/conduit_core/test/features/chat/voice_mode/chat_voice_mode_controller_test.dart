import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show coreStringsLocaleProvider, coreStringsProvider;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_availability.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart' show stopAnswerWait;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit_core/features/chat/voice_mode/reply_echo.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectMcpApprovalMetadataKey, kDirectTransport;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesApprovalMeta, kHermesTransport;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/full_sign_outs.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show forgetWaitingMessages, fullSignOutOver;
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart'
    show
        Dio,
        Headers,
        HttpClientAdapter,
        InterceptorsWrapper,
        RequestOptions,
        Response,
        ResponseBody;
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';
import '../../../support/openwebui_session_tokens.dart';

part 'chat_voice_mode_account_cases.dart';
part 'chat_voice_mode_account_end_cases.dart';
part 'chat_voice_mode_earlier_cases.dart';
part 'chat_voice_mode_echo_cases.dart';
part 'chat_voice_mode_fake_input.dart';
part 'chat_voice_mode_filler_cases.dart';
part 'chat_voice_mode_hold_cases.dart';
part 'chat_voice_mode_kept_words_cases.dart';
part 'chat_voice_mode_mute_cases.dart';
part 'chat_voice_mode_one_answer_cases.dart';
part 'chat_voice_mode_pause_cases.dart';
part 'chat_voice_mode_realtime_hold_cases.dart';
part 'chat_voice_mode_waits_cases.dart';

part 'chat_voice_mode_talk_over_cases.dart';

// Moved from the Flutter app's test/features/chat/voice_mode/ with the
// controller. The fakes implement the voice-mode ports the app binds; the
// launcher tests stay in the Flutter app, which owns navigation.

const _model = Model(id: 'test-model', name: 'Test Model');
const _fallbackModel = Model(id: 'fallback-model', name: 'Fallback Model');

final _voiceReadinessTestProvider = FutureProvider<VoiceCallEligibility>(
  resolveVoiceCallEligibility,
);
final _boundedVoiceReadinessTestProvider = FutureProvider<VoiceCallEligibility>(
  (ref) => resolveVoiceCallEligibility(
    ref,
    readinessTimeout: const Duration(milliseconds: 10),
  ),
);
final _voiceSocketTestProvider =
    NotifierProvider<_VoiceSocketTestController, SocketService?>(
      _VoiceSocketTestController.new,
    );

void main() {
  test('cancelSpeaking before start is an idempotent no-op', () async {
    final tts = _FakeTextToSpeechService();
    final container = ProviderContainer(
      overrides: [
        voiceModeSpeechProvider.overrideWithValue(tts),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.cancelSpeaking();

    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.idle);
    check(tts.stopStreamingCalls).equals(0);
    check(tts.stopCalls).equals(0);
  });

  test(
    'stopping a reply in flight ends its turn, and the next utterance goes '
    'out',
    () async {
      final input = _FakeVoiceInputService()
        ..serverSttAvailable = true
        ..sttPreference = SttPreference.serverOnly;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final sent = <String>[];
      // The first answer runs until generation is stopped, as a long reply or
      // a pending approval does.
      var replyGate = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(
              sttPreference: SttPreference.serverOnly,
              voiceBargeInEnabled: false,
            ),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          chatVoiceSendProvider.overrideWithValue((
            ref,
            text, {
            toolIds,
            contextAttachments,
            isVoiceMode = false,
            voice,
            onAssistantPlaceholderCreated, agreed,
          }) async {
            sent.add(text);
            await replyGate.future;
          }),
          stopGenerationProvider.overrideWithValue(() {
            if (!replyGate.isCompleted) replyGate.complete();
          }),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('first turn');
      await pumpEventQueue();
      check(sent).deepEquals(<String>['first turn']);
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.sending);

      await controller.cancelSpeaking();

      check(tts.stopStreamingCalls).equals(1);
      check(tts.stopCalls).equals(1);
      final afterSkip = container.read(chatVoiceModeControllerProvider);
      check(afterSkip.phase).equals(ChatVoiceModePhase.listening);
      check(afterSkip.spokenResponse).isEmpty();

      replyGate = Completer<void>()..complete();
      await input.completeCurrent('second turn after skip');
      await pumpEventQueue();
      check(sent).deepEquals(<String>['first turn', 'second turn after skip']);
      await controller.stop();
    },
  );

  test(
    'muting during a spoken reply keeps Stop Speaking available until it is '
    'used',
    () async {
      final input = _FakeVoiceInputService()
        ..serverSttAvailable = true
        ..sttPreference = SttPreference.serverOnly;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      var sendDone = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(
              sttPreference: SttPreference.serverOnly,
              voiceBargeInEnabled: false,
            ),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          chatVoiceSendProvider.overrideWithValue((
            ref,
            text, {
            toolIds,
            contextAttachments,
            isVoiceMode = false,
            voice,
            onAssistantPlaceholderCreated, agreed,
          }) async {
            sendDone.complete();
          }),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      sendDone = Completer<void>();
      await input.completeCurrent('first turn');
      await sendDone.future;
      tts.emitStarted();
      await pumpEventQueue();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.speaking);
      final beginsBeforeMute = input.beginCalls;

      await controller.toggleMute();

      final whileMutedSpeaking = container.read(
        chatVoiceModeControllerProvider,
      );
      check(whileMutedSpeaking.phase).equals(ChatVoiceModePhase.muted);
      check(whileMutedSpeaking.isMuted).isTrue();
      check(whileMutedSpeaking.canStopSpeaking).isTrue();
      check(input.beginCalls).equals(beginsBeforeMute);

      await controller.cancelSpeaking();

      final afterSkip = container.read(chatVoiceModeControllerProvider);
      check(afterSkip.phase).equals(ChatVoiceModePhase.muted);
      check(afterSkip.isMuted).isTrue();
      check(afterSkip.canStopSpeaking).isFalse();
      check(tts.stopStreamingCalls).equals(1);
      check(tts.stopCalls).equals(1);

      await controller.toggleMute();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.listening);
      check(input.beginCalls).equals(beginsBeforeMute + 1);
      await controller.stop();
    },
  );

  fakeTimeTest(
    'Stop Speaking leaves alone a turn that began while playback stopped',
    () async {
      final call = await _startBargeInCall();
      await _until(() => call.state.phase == ChatVoiceModePhase.speaking);
      final stopGate = Completer<void>();
      call.tts.firstStopStreamingGate = stopGate;

      final stopping = call.controller.cancelSpeaking();
      await _until(() => call.tts.stopStreamingCalls == 1);
      await call.input.completeCurrent('second barge in turn', close: false);
      await _until(() => call.tts.finishedTexts.length == 2);
      await _until(() => call.state.phase == ChatVoiceModePhase.speaking);
      final stopsBefore = call.stopGenerationCalls;
      final ttsStopsBefore = call.tts.stopCalls;

      stopGate.complete();
      await stopping;

      check(call.stopGenerationCalls).equals(stopsBefore);
      check(call.tts.stopCalls).equals(ttsStopsBefore);
      check(call.state.phase).equals(ChatVoiceModePhase.speaking);
      check(call.state.canStopSpeaking).isTrue();
      await call.controller.stop();
    },
  );

  fakeTimeTest('muting as a reply finishes does not keep Stop Speaking',
      () async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);
    final handoffGate = Completer<void>();
    call.input.nextResponseWaitHandoffGate = handoffGate;

    final muting = call.controller.toggleMute();
    await _until(() => call.input.responseWaitHandoffCalls == 1);
    call.tts.emitCompleted();
    await pumpEventQueue();
    handoffGate.complete();
    await muting;

    check(call.state.phase).equals(ChatVoiceModePhase.muted);
    check(call.state.canStopSpeaking).isFalse();
    await call.controller.stop();
  });

  test('cancelSpeaking while listening is an idempotent no-op', () async {
    final input = _FakeVoiceInputService();
    final tts = _FakeTextToSpeechService();
    final container = _callContainer(input, null, tts);
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    await input.completeCurrent(
      'still speaking',
      finalResult: false,
      close: false,
    );
    final beginsBefore = input.beginCalls;

    await controller.cancelSpeaking();

    check(tts.stopStreamingCalls).equals(0);
    check(tts.stopCalls).equals(0);
    check(input.beginCalls).equals(beginsBefore);
    final snapshot = container.read(chatVoiceModeControllerProvider);
    check(snapshot.phase).equals(ChatVoiceModePhase.listening);
    check(snapshot.transcript).equals('still speaking');
    await controller.stop();
  });

  test(
    'unmuting mid-reply resumes barge-in when willUseNativeLocalStt is true',
    () async {
      final input = _FakeVoiceInputService()
        ..nativeLocalStt = true
        ..willUseNativeLocalSttOverride = true;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      var sendDone = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(voiceBargeInEnabled: true),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          chatVoiceSendProvider.overrideWithValue((
            ref,
            text, {
            toolIds,
            contextAttachments,
            isVoiceMode = false,
            voice,
            onAssistantPlaceholderCreated, agreed,
          }) async {
            sendDone.complete();
          }),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      sendDone = Completer<void>();
      await input.completeCurrent('first turn', close: false);
      await sendDone.future;
      tts.emitStarted();
      await pumpEventQueue();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.speaking);

      await controller.toggleMute();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.muted);
      final beginsBeforeUnmute = input.beginCalls;

      await controller.toggleMute();

      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.speaking);
      check(input.beginCalls).equals(beginsBeforeUnmute + 1);
      await controller.stop();
    },
  );

  test(
    'start requests microphone access before opening its background lease',
    () async {
      final input = _FakeVoiceInputService()..permissionsGranted = false;
      final background = _FakeChatVoiceBackgroundCoordinator();
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(const AppSettings()),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            background,
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final result = await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false, admittedModel: _model);

      check(result).equals(ChatVoiceModeStartResult.failed);
      check(input.permissionCalls).equals(1);
      check(input.beginCalls).equals(0);
      check(background.started).isEmpty();
      final snapshot = container.read(chatVoiceModeControllerProvider);
      check(snapshot.phase).equals(ChatVoiceModePhase.error);
      // The host says this in the user's language; it never prints the
      // exception text.
      check(snapshot.errorKind).equals(ChatVoiceModeError.microphoneDenied);
    },
  );

  test('voice call follows model and socket ownership changes', () async {
    final hermesModel = hermesSyntheticModel();
    final firstSocket = SocketService(
      serverConfig: const ServerConfig(
        id: 'voice-socket-lease-a',
        name: 'Voice socket lease A',
        url: 'https://example.com',
      ),
    );
    final replacementSocket = SocketService(
      serverConfig: const ServerConfig(
        id: 'voice-socket-lease-b',
        name: 'Voice socket lease B',
        url: 'https://example.com',
      ),
    );
    final container = ProviderContainer(
      overrides: [
        preferredBackendProvider.overrideWith(_DirectPreferredBackend.new),
        selectedModelProvider.overrideWith(
          () => _SeededSelectedModel(hermesModel),
        ),
        socketServiceProvider.overrideWith(
          (ref) => ref.watch(_voiceSocketTestProvider),
        ),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(firstSocket.dispose);
    addTearDown(replacementSocket.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    check(
      await controller.start(
        startNewConversation: false,
        admittedModel: hermesModel,
      ),
    ).equals(ChatVoiceModeStartResult.started);
    check(firstSocket.backgroundActivityLeaseCount).equals(0);

    container.read(_voiceSocketTestProvider.notifier).set(firstSocket);
    await pumpEventQueue();
    check(firstSocket.backgroundActivityLeaseCount).equals(0);

    container
        .read(selectedModelProvider.notifier)
        .set(_model, allowHidden: true);
    await pumpEventQueue();
    check(firstSocket.backgroundActivityLeaseCount).equals(1);

    container.read(_voiceSocketTestProvider.notifier).set(replacementSocket);
    await pumpEventQueue();
    check(firstSocket.backgroundActivityLeaseCount).equals(0);
    check(replacementSocket.backgroundActivityLeaseCount).equals(1);

    container
        .read(selectedModelProvider.notifier)
        .set(hermesModel, allowHidden: true);
    await pumpEventQueue();
    check(replacementSocket.backgroundActivityLeaseCount).equals(1);
    container
        .read(selectedModelProvider.notifier)
        .set(_model, allowHidden: true);
    await pumpEventQueue();
    check(replacementSocket.backgroundActivityLeaseCount).equals(1);

    await controller.pause();
    check(replacementSocket.backgroundActivityLeaseCount).equals(1);
    await controller.stop();
    check(replacementSocket.backgroundActivityLeaseCount).equals(0);

    check(
      await controller.start(
        startNewConversation: false,
        admittedModel: _model,
      ),
    ).equals(ChatVoiceModeStartResult.started);
    check(replacementSocket.backgroundActivityLeaseCount).equals(1);
    container.dispose();
    check(replacementSocket.backgroundActivityLeaseCount).equals(0);
  });

  test('start cancels cleanly when its external owner disconnects', () async {
    final input = _FakeVoiceInputService()..initializeGate = Completer<bool>();
    final container = _callContainer(input);
    addTearDown(container.dispose);

    final conversation = Conversation(
      id: 'existing-chat',
      title: 'Existing chat',
      createdAt: DateTime(2024),
      updatedAt: DateTime(2024),
    );
    container.read(activeConversationProvider.notifier).set(conversation);
    var connected = true;
    final start = container
        .read(chatVoiceModeControllerProvider.notifier)
        .start(startNewConversation: true, shouldStart: () => connected);
    await _until(() => input.initializeCalls == 1);
    connected = false;
    input.initializeGate!.complete(true);

    check(await start).equals(ChatVoiceModeStartResult.cancelled);
    check(input.beginCalls).equals(0);
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.ended);
    check(container.read(activeConversationProvider)?.id)
        .equals(conversation.id);
  });

  for (final (also, givenUp, cleaned) in [
    ('', false, false),
    (', also while the one given up is cleaned up', true, false),
    (', also after that', true, true),
  ]) {
    test('End Call closes the panel at once while the start waits for an '
        'answer that never comes$also, and leaves the microphone to others', () {
      fakeAsync((clock) {
        final question = Completer<bool>();
        final input = _FakeVoiceInputService()..permissionGate = question;
        final container = _callContainer(input);
        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        );
        final microphone = container.read(recorderOwnershipProvider);
        ChatVoiceModePhase phase() =>
            container.read(chatVoiceModeControllerProvider).phase;

        unawaited(controller.start(startNewConversation: false));
        clock.flushMicrotasks();
        check(input.permissionCalls).equals(1);
        check(phase()).equals(ChatVoiceModePhase.starting);
        if (givenUp) {
          for (var i = 0; i < 90 && phase() != ChatVoiceModePhase.error; i++) {
            clock.elapse(const Duration(seconds: 1));
          }
          check(phase()).equals(ChatVoiceModePhase.error);
          check(microphone.use).equals(RecorderUse.call);
          if (cleaned) clock.elapse(const Duration(minutes: 1));
        }
        controller.stop().ignore();
        check(phase()).equals(ChatVoiceModePhase.ended);
        clock.elapse(const Duration(minutes: 2));
        check(phase()).equals(ChatVoiceModePhase.ended);
        // Dictation, a note's recording, a call in another chat.
        for (final use in [
          RecorderUse.composer,
          RecorderUse.note,
          RecorderUse.call,
        ]) {
          final other = Object();
          check(because: use.name, microphone.acquire(use, other)).isTrue();
          microphone.release(other);
        }

        question.complete(false);
        input.permissionGate = null;
        clock.elapse(const Duration(seconds: 1));
        check(phase()).equals(ChatVoiceModePhase.ended);
        unawaited(controller.start(startNewConversation: false));
        clock.elapse(const Duration(seconds: 1));
        check(phase()).equals(ChatVoiceModePhase.listening);
        controller.stop().ignore();
        clock.elapse(const Duration(seconds: 1));
        container.dispose();
        clock.elapse(const Duration(seconds: 1));
      });
    });
  }

  test('the next call asked for while the one given up is cleaned up starts '
      'once the microphone answers', () {
    fakeAsync((clock) {
      final question = Completer<bool>();
      final input = _FakeVoiceInputService()..permissionGate = question;
      final container = _callContainer(input);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      final microphone = container.read(recorderOwnershipProvider);
      ChatVoiceModePhase phase() =>
          container.read(chatVoiceModeControllerProvider).phase;

      unawaited(controller.start(startNewConversation: false));
      for (var i = 0; i < 90 && phase() != ChatVoiceModePhase.error; i++) {
        clock.elapse(const Duration(seconds: 1));
      }
      controller.stop().ignore();
      unawaited(controller.start(startNewConversation: false));
      question.complete(false);
      input.permissionGate = null;
      clock.elapse(const Duration(minutes: 1));
      check(phase()).equals(ChatVoiceModePhase.listening);
      check(microphone.use).equals(RecorderUse.call);
      controller.stop().ignore();
      clock.elapse(const Duration(seconds: 1));
      check(microphone.use).isNull();
      container.dispose();
      clock.elapse(const Duration(seconds: 1));
    });
  });

  test("ending a call on the system's call screen while it starts closes the "
      'panel at once and leaves the microphone to others', () {
    fakeAsync((clock) {
      final callKit = _AvailableCallKitService();
      final background = _FakeChatVoiceBackgroundCoordinator()
        ..starting = Completer<void>();
      final container = _callContainer(
        _FakeVoiceInputService(),
        callKit,
        null,
        null,
        const AppSettings(),
        background,
      );
      final microphone = container.read(recorderOwnershipProvider);
      ChatVoiceModePhase phase() =>
          container.read(chatVoiceModeControllerProvider).phase;

      unawaited(
        container
            .read(chatVoiceModeControllerProvider.notifier)
            .start(startNewConversation: false),
      );
      clock.elapse(const Duration(seconds: 1));
      check(background.started).isNotEmpty();
      check(phase()).equals(ChatVoiceModePhase.starting);
      callKit.emit(const VoiceCallKitEnded('call-1'));
      clock.flushMicrotasks();
      check(phase()).equals(ChatVoiceModePhase.ended);
      clock.elapse(const Duration(minutes: 2));
      check(phase()).equals(ChatVoiceModePhase.ended);
      check(microphone.use).isNull();
      container.dispose();
      clock.elapse(const Duration(seconds: 1));
    });
  });

  test('stop cancels a start waiting for voice readiness', () async {
    final input = _FakeVoiceInputService();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.loading,
        ),
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(_OwuiPreferredBackend.new),
        selectedModelProvider.overrideWith(_NullSelectedModel.new),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    final start = controller.start(startNewConversation: false);
    await _until(() => controller.isWaitingForStartReadiness);

    await controller.stop().timeout(const Duration(seconds: 1));

    check(await start.timeout(const Duration(seconds: 1)))
        .equals(ChatVoiceModeStartResult.cancelled);
    check(input.initializeCalls).equals(0);
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.idle);
  });

  test(
    'start surfaces eligibility failures before services initialize',
    () async {
      final container = ProviderContainer(
        overrides: [
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          reviewerModeProvider.overrideWithValue(true),
          selectedModelProvider.overrideWithValue(_model),
          voiceCallEligibilityProvider.overrideWith((ref) {
            throw StateError('eligibility exploded');
          }),
        ],
      );
      addTearDown(container.dispose);

      final result = await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false);
      final snapshot = container.read(chatVoiceModeControllerProvider);

      check(result).equals(ChatVoiceModeStartResult.failed);
      check(snapshot.phase).equals(ChatVoiceModePhase.error);
      check(snapshot.errorMessage).isNotNull().contains('eligibility exploded');
      // An unknown exception is only for logs; the host shows a generic line.
      check(snapshot.errorKind).equals(ChatVoiceModeError.other);
      check(snapshot.activeCallId).isNull();
    },
  );

  test('Android Power saving STT failure surfaces onDeviceSttPowerSave', () async {
    final input = _FakeVoiceInputService()
      ..beginListeningError = const VoiceInputPowerSaveException(
        'Native STT ANDROID_SPEECH_POWER_SAVE: blocked',
      );
    final container = _callContainer(input, _AvailableCallKitService());
    addTearDown(container.dispose);

    final result = await container
        .read(chatVoiceModeControllerProvider.notifier)
        .start(startNewConversation: false);
    final snapshot = container.read(chatVoiceModeControllerProvider);

    check(result).equals(ChatVoiceModeStartResult.failed);
    check(snapshot.phase).equals(ChatVoiceModePhase.error);
    check(snapshot.errorKind).equals(ChatVoiceModeError.onDeviceSttPowerSave);
  });

  test('timeout clears the active CallKit call from error state', () async {
    final input = _FakeVoiceInputService()
      ..beginListeningError = TimeoutException('voice input timed out');
    final callKit = _AvailableCallKitService();
    final container = _callContainer(input, callKit);
    addTearDown(container.dispose);
    addTearDown(callKit.dispose);

    final result = await container
        .read(chatVoiceModeControllerProvider.notifier)
        .start(startNewConversation: false);
    await _until(() => callKit.endedCallIds.contains('call-1'));
    final snapshot = container.read(chatVoiceModeControllerProvider);

    check(result).equals(ChatVoiceModeStartResult.failed);
    check(snapshot.phase).equals(ChatVoiceModePhase.error);
    check(snapshot.errorMessage).equals('Voice services timed out. Try again.');
    check(snapshot.errorKind).equals(ChatVoiceModeError.timeout);
    check(snapshot.activeCallId).isNull();
  });

  // A listen after the first has no start left to answer for it.
  for (final (name, pause, listenAgain) in [
    (
      'a pause',
      (ChatVoiceModeController call) => call.pause(),
      (ChatVoiceModeController call) => call.resume(),
    ),
    (
      'a mute',
      (ChatVoiceModeController call) => call.toggleMute(),
      (ChatVoiceModeController call) => call.toggleMute(),
    ),
  ]) {
    test('a listen that cannot begin after $name ends the call', () async {
      final input = _FakeVoiceInputService();
      final callKit = _AvailableCallKitService();
      final container = _callContainer(input, callKit);
      addTearDown(container.dispose);
      addTearDown(callKit.dispose);
      final call = container.read(chatVoiceModeControllerProvider.notifier);
      await call.start(startNewConversation: false);
      await pause(call);
      input.beginListeningError = const VoiceInputSpeechRefusedException('no');

      await listenAgain(call);

      final snapshot = container.read(chatVoiceModeControllerProvider);
      check(snapshot.phase).equals(ChatVoiceModePhase.error);
      check(snapshot.errorKind)
          .equals(ChatVoiceModeError.speechRecognitionDenied);
      check(callKit.endedCallIds).contains('call-1');
    });
  }

  // The microphone opens again on its own once speech ends.
  for (final (name, act, phase) in [
    (
      'a pause',
      (ChatVoiceModeController c) => c.pause(),
      ChatVoiceModePhase.paused,
    ),
    (
      'a mute',
      (ChatVoiceModeController c) => c.toggleMute(),
      ChatVoiceModePhase.muted,
    ),
    (
      'a pause and a resume',
      (ChatVoiceModeController c) => c.pause().then((_) => c.resume()),
      ChatVoiceModePhase.listening,
    ),
  ]) {
    test('a listen still beginning at $name changes nothing', () async {
      // The reply fails before or after its speech began. Until the old
      // microphone has stopped, the call still shows as speaking.
      for (final (opening, spoke) in [
        (true, false),
        (true, true),
        (false, false),
        (false, true),
      ]) {
        final input = _FakeVoiceInputService();
        final tts = _FakeTextToSpeechService();
        final container = _callContainer(input, null, tts, _sendUnanswered);
        addTearDown(container.dispose);
        final call = container.read(chatVoiceModeControllerProvider.notifier);
        await call.start(startNewConversation: false);
        await input.completeCurrent('speak this', close: false);
        await pumpEventQueue();
        if (spoke) tts.emitStarted();
        final gate = Completer<void>();
        opening
            ? input.nextBeginListeningGate = gate
            : input.nextStopListeningGate = gate;
        tts.emitError('the engine is gone');
        await pumpEventQueue();
        check(input.nextBeginListeningGate ?? input.nextStopListeningGate)
            .isNull();
        final acting = act(call);
        await pumpEventQueue();
        final begins = input.beginCalls;
        opening ? gate.completeError(StateError('late')) : gate.complete();
        await acting;
        await pumpEventQueue();
        check(
          because: 'opening: $opening, spoke: $spoke',
          container.read(chatVoiceModeControllerProvider).phase,
        ).equals(phase);
        check(input.beginCalls).equals(begins);
      }
    });
  }

  test('stop cancels a start during voice input initialization', () async {
    final input = _FakeVoiceInputService()..initializeGate = Completer<bool>();
    final container = _callContainer(input);
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    final start = controller.start(startNewConversation: false);
    await _until(() => input.initializeCalls == 1);

    final stop = controller.stop();
    input.initializeGate!.complete(true);

    check(await start.timeout(const Duration(seconds: 1)))
        .equals(ChatVoiceModeStartResult.cancelled);
    await stop.timeout(const Duration(seconds: 1));
    check(input.beginCalls).equals(0);
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.ended);
  });

  test('provider disposal cancels a start during initialization', () async {
    final input = _FakeVoiceInputService()..initializeGate = Completer<bool>();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );

    final start = container
        .read(chatVoiceModeControllerProvider.notifier)
        .start(startNewConversation: false);
    await _until(() => input.initializeCalls == 1);

    container.dispose();
    input.initializeGate!.complete(true);

    check(await start.timeout(const Duration(seconds: 1)))
        .equals(ChatVoiceModeStartResult.cancelled);
  });

  test('new voice conversation preserves an admitted model after selection '
      "changes, and is no choice of the user's that ends it", () async {
    final input = _FakeVoiceInputService();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        selectedModelProvider.overrideWith(
          () => _SeededSelectedModel(_fallbackModel),
        ),
        isManualModelSelectionProvider.overrideWith(_ManualModelSelection.new),
        modelsProvider.overrideWith(() => _FixedModels(const [_fallbackModel])),
        optimizedStorageServiceProvider.overrideWithValue(
          _FakeOptimizedStorageService(),
        ),
        appSettingsProvider.overrideWithValue(
          const AppSettings(defaultModel: 'fallback-model'),
        ),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);

    var admitted = 0;
    final asked = container
        .read(frontRequestsProvider)
        .ask(() => container.read(hermesSessionNavigationEpochProvider));
    final result = await container
        .read(chatVoiceModeControllerProvider.notifier)
        .start(
          startNewConversation: true,
          admittedModel: _model,
          shouldStart: () => asked.stands,
          onAdmitted: () => admitted++,
        );
    check(admitted).equals(1);
    check(
      await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: true, onAdmitted: () => admitted++),
    ).equals(ChatVoiceModeStartResult.alreadyActive);
    check(admitted).equals(1);
    final resolvedDefault = await container.read(defaultModelProvider.future);

    check(result).equals(ChatVoiceModeStartResult.started);
    check(resolvedDefault).identicalTo(_model);
    check(container.read(selectedModelProvider)).identicalTo(_model);
    check(container.read(isManualModelSelectionProvider)).isTrue();
  });

  test(
    'new voice conversation owns a transcript emitted during listener startup',
    () async {
      final input = _FakeVoiceInputService()
        ..bufferedFinalWhenIntensityStarts = 'first words';
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          reviewerModeProvider.overrideWithValue(true),
          selectedModelProvider.overrideWith(
            () => _SeededSelectedModel(_model),
          ),
          isManualModelSelectionProvider.overrideWith(
            _ManualModelSelection.new,
          ),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final existingConversation = Conversation(
        id: 'existing-chat',
        title: 'Existing chat',
        createdAt: DateTime(2024),
        updatedAt: DateTime(2024),
        messages: [
          ChatMessage(
            id: 'existing-message',
            role: 'user',
            content: 'existing words',
            timestamp: DateTime(2024),
          ),
        ],
      );
      container
          .read(activeConversationProvider.notifier)
          .set(existingConversation);
      final existingConversationSnapshots = <Conversation>[];
      final activeConversationSubscription = container.listen(
        activeConversationProvider,
        (_, next) {
          if (next?.id == existingConversation.id) {
            existingConversationSnapshots.add(next!);
          }
        },
        fireImmediately: true,
      );
      addTearDown(activeConversationSubscription.close);

      final result = await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: true);
      await _until(() {
        final active = container.read(activeConversationProvider);
        return active != null &&
            active.id != existingConversation.id &&
            active.messages.any((message) => message.content == 'first words');
      });

      final messages = container.read(chatMessagesProvider);
      final activeConversation = container.read(activeConversationProvider)!;
      check(result).equals(ChatVoiceModeStartResult.started);
      check(messages.first.content).equals('first words');
      check(messages.first.role).equals('user');
      final persistedTranscript = activeConversation.messages.firstWhere(
        (message) => message.content == 'first words',
      );
      check(persistedTranscript.role).equals('user');
      final oldConversationTranscripts = existingConversationSnapshots.expand(
        (conversation) => conversation.messages.where(
          (message) => message.content == 'first words',
        ),
      );
      check(oldConversationTranscripts).isEmpty();
      final activeConversationId = activeConversation.id;
      check(activeConversationId).isNotNull();
      check(activeConversationId)
          .not((id) => id.equals(existingConversation.id));
    },
  );

  test('voice eligibility allows trusted device Direct while signed out', () {
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(_directProfile, [
      DirectRemoteModel(id: 'voice-model'),
    ]).single;
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(model),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(_DirectDiscoverySignal.new),
      ],
    );
    addTearDown(container.dispose);

    final eligibility = container.read(voiceCallEligibilityProvider);

    check(eligibility.canStart).isTrue();
    check(eligibility.model).identicalTo(model);
  });

  test('voice eligibility still rejects signed-out OpenWebUI', () {
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(_model),
      ],
    );
    addTearDown(container.dispose);

    final eligibility = container.read(voiceCallEligibilityProvider);

    check(eligibility.canStart).isFalse();
    check(eligibility.reason)
        .equals(VoiceCallEligibilityReason.authenticationRequired);
    check(eligibility.refusal).equals(VoiceCallRefusal.signInRequired);
  });

  test('voice eligibility says a LibreChat chat has no voice calls, rather '
      'than ask for a sign-in', () {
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
      ],
    );
    addTearDown(container.dispose);

    final eligibility = container.read(voiceCallEligibilityProvider);

    check(eligibility.canStart).isFalse();
    check(eligibility.reason)
        .equals(VoiceCallEligibilityReason.backendUnsupported);
    check(eligibility.refusal).equals(VoiceCallRefusal.backendUnsupported);
  });

  test('voice eligibility explains incomplete Hermes configuration', () {
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
        hermesConfigProvider.overrideWith(
          () => _FixedHermesConfig(
            const HermesConfig(
              enabled: true,
              baseUrl: 'https://hermes.example/v1',
            ),
          ),
        ),
        hermesSecretsLoadingProvider.overrideWith(_SettledHermesSecrets.new),
      ],
    );
    addTearDown(container.dispose);

    final eligibility = container.read(voiceCallEligibilityProvider);

    check(eligibility.canStart).isFalse();
    check(eligibility.reason)
        .equals(VoiceCallEligibilityReason.backendUnavailable);
    check(eligibility.refusal).equals(VoiceCallRefusal.hermesUnavailable);
  });

  test('voice readiness waits for Hermes secrets to hydrate', () async {
    final container = ProviderContainer(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.needsLogin,
        ),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
        hermesConfigProvider.overrideWith(_HydratingHermesConfig.new),
        hermesSecretsLoadingProvider.overrideWith(_LoadingHermesSecrets.new),
      ],
    );
    addTearDown(container.dispose);

    var completed = false;
    final readiness = container.read(_voiceReadinessTestProvider.future).then((
      value,
    ) {
      completed = true;
      return value;
    });
    await Future<void>.delayed(Duration.zero);
    check(completed).isFalse();

    (container.read(hermesConfigProvider.notifier) as _HydratingHermesConfig)
        .finishHydration();
    container.read(hermesSecretsLoadingProvider.notifier).set(false);
    final eligibility = await readiness;

    check(eligibility.canStart).isTrue();
  });

  test(
    'voice readiness restores Hermes model after cold-start hydration',
    () async {
      final container = ProviderContainer(
        overrides: [
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.loading,
          ),
          reviewerModeProvider.overrideWithValue(false),
          preferredBackendProvider.overrideWith(_HermesPreferredBackend.new),
          selectedModelProvider.overrideWith(_NullSelectedModel.new),
          isManualModelSelectionProvider.overrideWith(
            _ManualModelSelection.new,
          ),
          hermesConfigProvider.overrideWith(_HydratingHermesConfig.new),
          hermesSecretsLoadingProvider.overrideWith(_LoadingHermesSecrets.new),
        ],
      );
      addTearDown(container.dispose);

      var completed = false;
      final readiness = container.read(_voiceReadinessTestProvider.future).then(
        (value) {
          completed = true;
          return value;
        },
      );
      await Future<void>.delayed(Duration.zero);
      check(completed).isFalse();

      (container.read(hermesConfigProvider.notifier) as _HydratingHermesConfig)
          .finishHydration();
      container.read(hermesSecretsLoadingProvider.notifier).set(false);
      final eligibility = await readiness;

      check(eligibility.canStart).isTrue();
      check(eligibility.model)
          .isNotNull()
          .has((model) => model.id, 'id')
          .equals(hermesSyntheticModel().id);
      check(container.read(isManualModelSelectionProvider)).isFalse();
    },
  );

  test(
    'voice readiness restores device Direct model while OWUI auth loads',
    () async {
      final registry = DirectModelRegistry();
      final model = registry.replaceProfileModels(_directProfile, [
        DirectRemoteModel(id: 'cold-start-voice-model'),
      ]).single;
      final container = ProviderContainer(
        overrides: [
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.loading,
          ),
          reviewerModeProvider.overrideWithValue(false),
          preferredBackendProvider.overrideWith(_DirectPreferredBackend.new),
          selectedModelProvider.overrideWith(_NullSelectedModel.new),
          isManualModelSelectionProvider.overrideWith(
            _ManualModelSelection.new,
          ),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(
            () => _FixedDirectDiscovery(model),
          ),
          appSettingsProvider.overrideWithValue(
            AppSettings(defaultModel: model.id),
          ),
        ],
      );
      addTearDown(container.dispose);

      final eligibility = await container.read(
        _voiceReadinessTestProvider.future,
      );

      check(eligibility.canStart).isTrue();
      check(eligibility.model?.id).equals(model.id);
      check(container.read(isManualModelSelectionProvider)).isFalse();
    },
  );

  test(
    'voice readiness stops when Hermes model restoration is rejected',
    () async {
      final container = ProviderContainer(
        overrides: [
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.loading,
          ),
          reviewerModeProvider.overrideWithValue(false),
          preferredBackendProvider.overrideWith(_HermesPreferredBackend.new),
          selectedModelProvider.overrideWith(_IgnoringSelectedModel.new),
          isManualModelSelectionProvider.overrideWith(
            _ManualModelSelection.new,
          ),
          hermesConfigProvider.overrideWith(
            () => _FixedHermesConfig(_usableHermesConfig),
          ),
          hermesSecretsLoadingProvider.overrideWith(_SettledHermesSecrets.new),
        ],
      );
      addTearDown(container.dispose);

      final eligibility = await container
          .read(_boundedVoiceReadinessTestProvider.future)
          .timeout(const Duration(seconds: 1));

      check(eligibility.canStart).isFalse();
      check(eligibility.reason)
          .equals(VoiceCallEligibilityReason.modelRequired);
    },
  );

  fakeTimeTest(
    'sends transcript through chat voice mode and resumes listening',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService();
      final background = _FakeChatVoiceBackgroundCoordinator();
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            background,
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      expect(input.beginCalls, 1);
      expect(audioSession.listeningCalls, 1);
      expect(
        container.read(chatVoiceModeControllerProvider).phase,
        ChatVoiceModePhase.listening,
      );

      await input.completeCurrent('hello assistant');
      await _until(() => tts.finishedTexts.isNotEmpty);

      final messages = container.read(chatMessagesProvider);
      expect(messages.first.content, 'hello assistant');
      expect(messages.first.role, 'user');
      expect(messages.last.role, 'assistant');
      expect(messages.last.isStreaming, isFalse);
      expect(background.keepAliveCalls, 1);
      expect(tts.startedStreaming, isTrue);
      expect(tts.fedTexts.join('\n'), contains('Conduit'));

      await _until(() => input.beginCalls == 2);
      expect(
        container.read(chatVoiceModeControllerProvider).phase,
        ChatVoiceModePhase.listening,
      );
    },
  );

  fakeTimeTest(
    'second voice turn does not replay the first assistant response',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService();
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('alpha unique voice turn');
      await _until(() => tts.finishedTexts.length == 1);
      expect(audioSession.speakingCalls, greaterThanOrEqualTo(1));
      final firstSpoken = tts.finishedTexts.single ?? '';
      expect(firstSpoken, contains('alpha unique voice turn'));

      await _until(() => input.beginCalls == 2);
      await input.completeCurrent('bravo unique voice turn');
      await _until(() => tts.finishedTexts.length == 2);
      final secondSpoken = tts.finishedTexts.last ?? '';

      expect(secondSpoken, contains('bravo unique voice turn'));
      expect(secondSpoken, isNot(contains('alpha unique voice turn')));
    },
  );

  test(
    'assistant response errors end voice mode without speaking emptiness',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('trigger a failed response');
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.sending,
      );
      final assistant = container
          .read(chatMessagesProvider)
          .lastWhere((message) => message.role == 'assistant');
      container
          .read(chatMessagesProvider.notifier)
          .failLastStreamingAssistant(
            StateError('network unavailable'),
            assistantMessageId: assistant.id,
          );

      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.error,
      );
      check(container.read(chatVoiceModeControllerProvider).errorMessage)
          .equals('Something went wrong with this answer. Try again.');
      check(tts.finishedTexts).isEmpty();
    },
  );

  test('response-wait capture failure ends and cleans up the call', () async {
    final input = _FakeVoiceInputService();
    final audioSession = _FakeChatVoiceAudioSessionCoordinator()
      ..throwOnResponseWaitBegin = true;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(audioSession),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    final responseWaitStopsBeforeTurn = audioSession.responseWaitEndCalls;
    await input.completeCurrent('trigger capture failure');
    await _until(
      () =>
          container.read(chatVoiceModeControllerProvider).phase ==
          ChatVoiceModePhase.error,
    );

    check(container.read(chatVoiceModeControllerProvider).errorMessage)
        .isNotNull()
        .contains('response-wait capture failed');
    check(audioSession.responseWaitEndCalls)
        .isGreaterThan(responseWaitStopsBeforeTurn);
  });

  test(
    'does not send partial-only transcript when listening completes',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService();
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('partial transcript', finalResult: false);
      await _until(() => input.beginCalls == 2);

      check(container.read(chatMessagesProvider)).isEmpty();
      check(tts.startedStreaming).isFalse();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.listening);
    },
  );

  fakeTimeTest(
    'native STT pauses during assistant speech when barge-in is disabled',
    () async {
      final input = _FakeVoiceInputService()..nativeLocalStt = true;
      final tts = _FakeTextToSpeechService();
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      input.stopCalls = 0;
      await input.completeCurrent('continuous final', close: false);
      await _until(() => tts.finishedTexts.isNotEmpty);
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.listening,
      );

      check(container.read(chatMessagesProvider).first.content)
          .equals('continuous final');
      check(input.beginCalls).equals(2);
      check(input.stopCalls).isGreaterThan(0);
      check(input.isListening).isTrue();
      await controller.stop();
    },
  );

  fakeTimeTest('failed assistant speech resumes listening', () async {
    final input = _FakeVoiceInputService()..nativeLocalStt = true;
    final tts = _FakeTextToSpeechService()..holdCompletion = true;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(tts),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    await controller.start(startNewConversation: false);
    await input.completeCurrent('speak this', close: false);
    await _until(() => tts.finishedTexts.isNotEmpty);

    // TTS never completes; it fails instead. The recognizer was stopped for
    // playback, so the turn must still end and listening must resume.
    tts.emitError('tts engine unavailable');
    await _until(
      () =>
          container.read(chatVoiceModeControllerProvider).phase ==
          ChatVoiceModePhase.listening,
    );

    // Resuming clears the error banner, so the recovery itself is the
    // assertion: the recognizer is live again instead of stranded.
    check(input.isListening).isTrue();
    check(input.beginCalls).equals(2);
    await controller.stop();
  });

  test(
    'starts on the speakerphone when no audio accessory is attached',
    () async {
      final audioSession = _FakeChatVoiceAudioSessionCoordinator()
        ..defaultsToSpeakerphone = true;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      await controller.start(startNewConversation: false);
      await pumpEventQueue();

      check(audioSession.defaultRouteCalls).equals(1);
      check(
        container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled,
      ).isTrue();

      // The default is only a starting point: the button still turns it off.
      await controller.toggleSpeakerphone();
      check(
        container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled,
      ).isFalse();
      check(audioSession.speakerphoneCalls).deepEquals(<bool>[false]);

      await controller.stop();
    },
  );

  test('follows the audio route the coordinator picks mid-call', () async {
    final audioSession = _FakeChatVoiceAudioSessionCoordinator()
      ..defaultsToSpeakerphone = true;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(audioSession),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    await controller.start(startNewConversation: false);
    await pumpEventQueue();
    check(container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled)
        .isTrue();

    // A headset connected mid-call takes playback off the loudspeaker, and the
    // overlay's speaker button has to say so.
    audioSession.routeChanges.add(false);
    await pumpEventQueue();
    check(container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled)
        .isFalse();

    audioSession.routeChanges.add(true);
    await pumpEventQueue();
    check(container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled)
        .isTrue();

    await controller.stop();

    // A late event from a torn-down call cannot revive the speaker state.
    audioSession.routeChanges.add(true);
    await pumpEventQueue();
    check(container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled)
        .isFalse();
  });

  test(
    'speakerphone toggle drives the audio session on every platform',
    () async {
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      await controller.start(startNewConversation: false);

      check(
        container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled,
      ).isFalse();
      await controller.toggleSpeakerphone();
      check(
        container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled,
      ).isTrue();
      await controller.toggleSpeakerphone();
      check(
        container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled,
      ).isFalse();

      check(audioSession.speakerphoneCalls).deepEquals(<bool>[true, false]);
      await controller.stop();
    },
  );

  test('speakerphone toggle stays put when the platform refuses', () async {
    final audioSession = _FakeChatVoiceAudioSessionCoordinator()
      ..speakerphoneRouteApplies = false;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(audioSession),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    await controller.start(startNewConversation: false);

    await controller.toggleSpeakerphone();

    // Audio is still coming out of the earpiece, so a button that flipped to
    // speaker would be pointing at a route nobody is hearing.
    check(container.read(chatVoiceModeControllerProvider).isSpeakerphoneEnabled)
        .isFalse();
    check(audioSession.speakerphoneCalls).deepEquals(<bool>[true]);
    await controller.stop();
  });

  fakeTimeTest(
    'queues final transcripts that arrive while the previous final is sending',
    () async {
      final input = _FakeVoiceInputService()..nativeLocalStt = true;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      var stopGenerationCalls = 0;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(voiceBargeInEnabled: true),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          stopGenerationProvider.overrideWithValue(() {
            stopGenerationCalls += 1;
          }),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('first queued final', close: false);
      await input.completeCurrent('second queued final', close: false);
      await input.completeCurrent('third queued final', close: false);
      await _until(
        () =>
            container
                .read(chatMessagesProvider)
                .where((message) => message.role == 'user')
                .length ==
            3,
      );

      final userMessages = container
          .read(chatMessagesProvider)
          .where((message) => message.role == 'user')
          .map((message) => message.content)
          .toList();
      check(userMessages).deepEquals(<String>[
        'first queued final',
        'second queued final',
        'third queued final',
      ]);
      await _until(() => tts.finishedTexts.length == 3);
      check(stopGenerationCalls).equals(2);
      check(input.beginCalls).equals(1);
      await controller.stop();
    },
  );

  fakeTimeTest(
    'barge-in stops assistant playback and sends the next final transcript',
    () async {
      final input = _FakeVoiceInputService()..nativeLocalStt = true;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      var stopGenerationCalls = 0;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(voiceBargeInEnabled: true),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          stopGenerationProvider.overrideWithValue(() {
            stopGenerationCalls += 1;
          }),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('first assistant turn', close: false);
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.speaking,
      );

      await input.completeCurrent('second barge in turn', close: false);
      await _until(() => stopGenerationCalls == 1);
      await _until(
        () =>
            container
                .read(chatMessagesProvider)
                .where((message) => message.role == 'user')
                .length ==
            2,
      );

      final userMessages = container
          .read(chatMessagesProvider)
          .where((message) => message.role == 'user')
          .map((message) => message.content)
          .toList();
      check(userMessages)
          .deepEquals(<String>['first assistant turn', 'second barge in turn']);
      await _until(() => tts.finishedTexts.length == 2);
      check(tts.stopStreamingCalls).equals(1);
      check(tts.stopCalls).equals(1);
      check(input.beginCalls).equals(1);
      await controller.stop();
    },
  );

  fakeTimeTest(
    'barge-in ignores the assistant reply heard back through the microphone',
    () async {
      final input = _FakeVoiceInputService()..nativeLocalStt = true;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      var stopGenerationCalls = 0;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(voiceBargeInEnabled: true),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          stopGenerationProvider.overrideWithValue(() {
            stopGenerationCalls += 1;
          }),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('first assistant turn', close: false);
      await _until(() => tts.finishedTexts.isNotEmpty);
      tts.emitChunkStarted(0);
      await _until(
        () => container
            .read(chatVoiceModeControllerProvider)
            .spokenResponse
            .trim()
            .isNotEmpty,
      );

      // On a loudspeaker without echo cancellation, the recognizer hears the
      // reply and returns it as a transcript: lower case, no punctuation, and
      // sometimes a word misheard (#900).
      final spoken = RegExp(r"[\w']+")
          .allMatches(
            container
                .read(chatVoiceModeControllerProvider)
                .spokenResponse
                .toLowerCase(),
          )
          .map((match) => match[0]!)
          .toList();
      check(spoken.length).isGreaterOrEqual(4);
      await input.completeCurrent(spoken.join(' '), close: false);
      await input.completeCurrent(
        [...spoken.take(spoken.length - 1), 'penguin'].join(' '),
        close: false,
      );
      await input.completeCurrent('wait, what about penguins', close: false);
      await _until(
        () =>
            container
                .read(chatMessagesProvider)
                .where((message) => message.role == 'user')
                .length ==
            2,
      );

      final userMessages = container
          .read(chatMessagesProvider)
          .where((message) => message.role == 'user')
          .map((message) => message.content)
          .toList();
      check(userMessages).deepEquals(<String>[
        'first assistant turn',
        'wait, what about penguins',
      ]);
      check(stopGenerationCalls).equals(1);
      await controller.stop();
    },
  );

  _replyEchoTests();
  _fillerSoundTests();
  _answerErrorTests();
  _holdToTalkTests();
  _muteTests();
  _oneAnswerTests();
  group('the account a call is in', _accountCases);
  group('a call that should end', _accountEndCases);
  group('words said to a voice as the account goes', _keptWordsCases);
  _pauseTests();
  _waitsTests();

  _talkOverTests();

  for (final (:bargeIn, :serverRecorder, :voiceChat) in const [
    (bargeIn: false, serverRecorder: false, voiceChat: false),
    (bargeIn: true, serverRecorder: false, voiceChat: true),
    (bargeIn: false, serverRecorder: true, voiceChat: true),
  ]) {
    fakeTimeTest('iOS speaks '
        '${voiceChat ? 'in voice chat' : 'at media loudness'} with '
        'barge-in ${bargeIn ? 'on' : 'off'}'
        '${serverRecorder ? ' and the server recorder held' : ''}', () async {
      final input = _FakeVoiceInputService()..nativeLocalStt = !serverRecorder;
      if (serverRecorder) {
        input
          ..localSttAvailable = false
          ..serverSttAvailable = true
          ..sttPreference = SttPreference.serverOnly
          ..holdServerRecorderOnComplete = true;
      }
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            AppSettings(
              voiceBargeInEnabled: bargeIn,
              sttPreference: serverRecorder
                  ? SttPreference.serverOnly
                  : SttPreference.deviceOnly,
            ),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceModePlatformProvider.overrideWithValue(
            const _IosVoiceModePlatform(),
          ),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent(
        'how loud is the reply',
        close: serverRecorder,
      );
      await _until(() => tts.finishedTexts.isNotEmpty);

      // Voice chat's processing plays the reply far quieter than media
      // (#912), so it is kept for when something still listens through it.
      check(audioSession.speakingCalls).equals(1);
      check(audioSession.bargeInSpeakingCalls).equals(voiceChat ? 1 : 0);
      await controller.stop();
    });
  }

  test('tracks the spoken assistant chunk and word progress', () async {
    final input = _FakeVoiceInputService();
    final tts = _FakeTextToSpeechService()..holdCompletion = true;
    final container = _callContainer(input, null, tts, _sendUnanswered);
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    await input.completeCurrent('show karaoke progress');
    await pumpEventQueue();
    container.read(chatMessagesProvider.notifier).addMessage(
          ChatMessage(
            id: 'reply',
            role: 'assistant',
            content: 'The first sentence. And the second.',
            timestamp: DateTime.utc(2026),
          ),
        );
    await pumpEventQueue();
    check(tts.finishedTexts).length.equals(1);

    tts.emitChunkStarted(0);
    await pumpEventQueue();
    check(container.read(chatVoiceModeControllerProvider).spokenResponse)
        .equals('The first sentence.');

    tts.emitWordProgress(4, 9);
    await pumpEventQueue();

    final snapshot = container.read(chatVoiceModeControllerProvider);
    check(snapshot.phase).equals(ChatVoiceModePhase.speaking);
    check(snapshot.spokenResponse).equals('The first sentence.');
    check(snapshot.spokenWordStart).equals(4);
    check(snapshot.spokenWordEnd).equals(9);

    await controller.stop();
  });

  fakeTimeTest(
    'keeps a CallKit response alive while the app is backgrounded',
    () async {
      final input = _FakeVoiceInputService()
        ..localSttAvailable = false
        ..serverSttAvailable = true
        ..sttPreference = SttPreference.serverOnly;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final callKit = _AvailableCallKitService();
      final background = _FakeChatVoiceBackgroundCoordinator();
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final lifecycle = FakeAppLifecycle();
      addTearDown(lifecycle.dispose);
      final container = ProviderContainer(
        overrides: [
          appLifecycleProvider.overrideWithValue(lifecycle),
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(sttPreference: SttPreference.serverOnly),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(callKit),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            background,
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(callKit.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);

      expect(background.started, hasLength(1));
      expect(background.started.single.leaseId, startsWith('chat-voice-mode-'));
      expect(background.started.single.requiresMicrophone, isTrue);
      expect(background.externalAudioSessionOwners, contains(false));
      expect(input.managedAudioFlags, <bool>[true]);
      expect(audioSession.listeningCalls, 1);
      expect(audioSession.registeredCallIds, <String>['call-1']);
      await _until(() => callKit.connectedCallIds.contains('call-1'));

      lifecycle.emit(AppLifecyclePhase.paused);
      final responseWaitStopsBeforeTurn = audioSession.responseWaitEndCalls;
      await input.completeCurrent('background voice response');
      await _until(() => tts.finishedTexts.isNotEmpty);

      expect(tts.fedTexts.join('\n'), contains('background voice response'));
      expect(audioSession.responseWaitCallIds, <String?>['call-1']);
      expect(audioSession.responseWaitEndCalls, responseWaitStopsBeforeTurn);

      tts.emitCompleted();
      await _until(() => input.beginCalls == 2);
      expect(
        audioSession.responseWaitEndCalls,
        greaterThan(responseWaitStopsBeforeTurn),
      );

      await controller.stop();

      expect(background.stopped, <String>[background.started.single.leaseId]);
      expect(callKit.endedCallIds, <String>['call-1']);
      expect(background.externalAudioSessionOwners.last, isFalse);
      expect(audioSession.deactivateCalls, 1);
    },
  );

  fakeTimeTest(
    'muting keeps response-wait capture and surfaces runtime failure',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('keep the muted response alive');
      await _until(() => tts.finishedTexts.isNotEmpty);
      final responseWaitStopsBeforeMute = audioSession.responseWaitEndCalls;

      await controller.toggleMute();

      check(container.read(chatVoiceModeControllerProvider).isMuted).isTrue();
      check(audioSession.responseWaitCallIds).deepEquals(<String?>[null]);
      check(audioSession.responseWaitEndCalls)
          .equals(responseWaitStopsBeforeMute);

      audioSession.emitResponseCaptureStreamError(
        StateError('native response capture route failed'),
      );
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.error,
      );
      check(container.read(chatVoiceModeControllerProvider).errorMessage)
          .isNotNull()
          .contains('native response capture route failed');
    },
  );

  test(
    'stale response handoffs finish before teardown and replacement',
    () async {
      final handoffGate = Completer<void>();
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      input.nextResponseWaitHandoffGate = handoffGate;
      await input.completeCurrent('stale first response');
      await pumpEventQueue();
      check(input.responseWaitHandoffCalls).equals(1);

      final responseWaitStopsBeforeTeardown = audioSession.responseWaitEndCalls;
      final captureStartsBeforeTeardown =
          audioSession.responseWaitCallIds.length;
      container.invalidate(chatVoiceModeControllerProvider);
      final replacement = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      final replacementStart = replacement.start(startNewConversation: false);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      check(audioSession.responseWaitEndCalls)
          .equals(responseWaitStopsBeforeTeardown);
      check(input.beginCalls).equals(1);

      handoffGate.complete();
      await replacementStart;

      check(audioSession.responseWaitCallIds.length)
          .equals(captureStartsBeforeTeardown);
      check(input.nativeCaptureDetachedForResponseWait).isFalse();
      check(input.beginCalls).equals(2);

      final sendHandoffGate = Completer<void>();
      input.nextResponseWaitHandoffGate = sendHandoffGate;
      await input.completeCurrent('stale replacement response');
      await pumpEventQueue();
      check(input.responseWaitHandoffCalls).equals(2);

      final responseWaitStopsBeforeSendTeardown =
          audioSession.responseWaitEndCalls;
      final captureStartsBeforeSendTeardown =
          audioSession.responseWaitCallIds.length;
      final speakingCallsBeforeSendTeardown = audioSession.speakingCalls;
      container.invalidate(chatVoiceModeControllerProvider);
      final secondReplacement = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      final secondReplacementStart = secondReplacement.start(
        startNewConversation: false,
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      check(audioSession.responseWaitEndCalls)
          .equals(responseWaitStopsBeforeSendTeardown);
      check(input.beginCalls).equals(2);

      sendHandoffGate.complete();
      await secondReplacementStart;

      check(audioSession.responseWaitCallIds.length)
          .equals(captureStartsBeforeSendTeardown);
      check(audioSession.speakingCalls).equals(speakingCallsBeforeSendTeardown);
      check(input.nativeCaptureDetachedForResponseWait).isFalse();
      check(input.beginCalls).equals(3);
      await secondReplacement.stop();
    },
  );

  fakeTimeTest(
    'server recorder owns response wait and resumes without restart',
    () async {
      final input = _FakeVoiceInputService()
        ..localSttAvailable = false
        ..serverSttAvailable = true
        ..sttPreference = SttPreference.serverOnly
        ..holdServerRecorderOnComplete = true;
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(
            const AppSettings(sttPreference: SttPreference.serverOnly),
          ),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      final stopsBeforeTurn = input.stopCalls;
      await input.completeCurrent('keep one live server recorder');
      await _until(() => tts.finishedTexts.isNotEmpty);
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.speaking,
      );

      check(input.responseWaitHandoffCalls).equals(1);
      check(input.isHoldingServerRecorderForResponse).isTrue();
      check(input.stopCalls).equals(stopsBeforeTurn);
      check(audioSession.responseWaitCallIds).isEmpty();

      await controller.toggleMute();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.muted);
      await controller.toggleMute();
      check(container.read(chatVoiceModeControllerProvider).isMuted).isFalse();
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.speaking);
      check(input.isHoldingServerRecorderForResponse).isTrue();
      check(input.beginCalls).equals(1);
      check(input.stopCalls).equals(stopsBeforeTurn);
      check(audioSession.responseWaitCallIds).isEmpty();

      tts.emitCompleted();
      await _until(() => input.beginCalls == 2);
      check(input.isHoldingServerRecorderForResponse).isFalse();
      check(input.stopCalls).equals(stopsBeforeTurn);

      await controller.stop();
    },
  );

  fakeTimeTest('fails the call when held server response capture dies',
      () async {
    final input = _FakeVoiceInputService()
      ..localSttAvailable = false
      ..serverSttAvailable = true
      ..sttPreference = SttPreference.serverOnly
      ..holdServerRecorderOnComplete = true;
    final tts = _FakeTextToSpeechService()..holdCompletion = true;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(
          const AppSettings(sttPreference: SttPreference.serverOnly),
        ),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(tts),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(input.closeResponseCaptureFailures);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    await input.completeCurrent('keep server capture failure visible');
    await _until(
      () =>
          input.isHoldingServerRecorderForResponse &&
          tts.finishedTexts.isNotEmpty,
    );
    check(container.read(chatVoiceModeControllerProvider).canStopSpeaking)
        .isTrue();

    input.emitResponseCaptureFailure(StateError('held microphone failed'));
    await _until(
      () =>
          container.read(chatVoiceModeControllerProvider).phase ==
          ChatVoiceModePhase.error,
    );

    check(container.read(chatVoiceModeControllerProvider).errorMessage)
        .isNotNull()
        .contains('held microphone failed');
    check(container.read(chatVoiceModeControllerProvider).canStopSpeaking)
        .isFalse();
    check(input.isHoldingServerRecorderForResponse).isFalse();
    check(input.stopCalls).isGreaterThan(0);
  });

  fakeTimeTest('pausing during sending defers assistant TTS until resume',
      () async {
    final input = _FakeVoiceInputService();
    final tts = _FakeTextToSpeechService();
    final audioSession = _FakeChatVoiceAudioSessionCoordinator();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(tts),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(audioSession),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    await input.completeCurrent('pause while sending unique voice turn');
    await _until(
      () =>
          container.read(chatVoiceModeControllerProvider).phase ==
          ChatVoiceModePhase.sending,
    );

    await controller.pause();
    await Future<void>.delayed(const Duration(milliseconds: 900));

    expect(
      container.read(chatVoiceModeControllerProvider).phase,
      ChatVoiceModePhase.paused,
    );
    expect(tts.pauseCalls, 1);
    expect(tts.fedTexts, isEmpty);
    expect(tts.finishedTexts, isEmpty);
    expect(audioSession.responseWaitCallIds, <String?>[null]);

    await controller.resume();
    expect(audioSession.responseWaitCallIds, <String?>[null, null]);
    await _until(() => tts.finishedTexts.isNotEmpty);

    expect(tts.finishedTexts.single, isNotEmpty);
    await _until(() => input.beginCalls == 2);
    expect(
      container.read(chatVoiceModeControllerProvider).phase,
      ChatVoiceModePhase.listening,
    );

    await controller.stop();
  });

  fakeTimeTest(
    'responseDone finalizes assistant speech while the message still streams',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('response done marker unique voice turn');
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.sending,
      );
      final assistant = _lastAssistant(container);
      check(assistant.isStreaming).isTrue();
      check(tts.finishedTexts).isEmpty();

      // Mirror the transport: a terminal finish reason flushes the buffer and
      // marks responseDone without touching isStreaming.
      container
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            assistant.id,
            (m) => m.copyWith(
              content: 'Response settled before transport close.',
              metadata: {...?m.metadata, 'responseDone': true},
            ),
          );

      await _until(() => tts.finishedTexts.isNotEmpty);
      check(_lastAssistant(container).isStreaming).isTrue();
      check(tts.finishedTexts.length).equals(1);
      check(tts.finishedTexts.single ?? '').isNotEmpty();

      // The later done event flips isStreaming; it must not finalize twice.
      await _until(() => !_lastAssistant(container).isStreaming);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      check(tts.finishedTexts.length).equals(1);

      await controller.stop();
    },
  );

  test(
    'responseDone speaks the settled message, not a stale streaming frame',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService()..holdCompletion = true;
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('stale streaming frame unique voice turn');
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.sending,
      );
      final assistant = _lastAssistant(container);
      check(assistant.isStreaming).isTrue();

      // The visible streaming frame lags behind the flushed message when the
      // terminal finish reason lands; the message is the settled text.
      container
          .read(streamingContentProvider.notifier)
          .set('The settled answer is');
      container
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            assistant.id,
            (m) => m.copyWith(
              content: 'The settled answer is complete and final.',
              metadata: {...?m.metadata, 'responseDone': true},
            ),
          );

      await _until(() => tts.finishedTexts.isNotEmpty);
      check(tts.finishedTexts.single ?? '')
          .equals('The settled answer is complete and final.');

      await controller.stop();
    },
  );

  fakeTimeTest(
    'responseDone while paused defers speech and flushes once on resume',
    () async {
      final input = _FakeVoiceInputService();
      final tts = _FakeTextToSpeechService();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(startNewConversation: false);
      await input.completeCurrent('paused response done unique voice turn');
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.sending,
      );

      await controller.pause();
      expect(
        container.read(chatVoiceModeControllerProvider).phase,
        ChatVoiceModePhase.paused,
      );
      final assistant = _lastAssistant(container);
      check(assistant.isStreaming).isTrue();
      container
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            assistant.id,
            (m) => m.copyWith(
              content: 'Response settled before transport close.',
              metadata: {...?m.metadata, 'responseDone': true},
            ),
          );
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(
        container.read(chatVoiceModeControllerProvider).phase,
        ChatVoiceModePhase.paused,
      );
      check(tts.finishedTexts).isEmpty();

      await controller.resume();
      await _until(() => tts.finishedTexts.isNotEmpty);
      // The deferred finalization flushes on resume, before transport close.
      check(_lastAssistant(container).isStreaming).isTrue();
      check(tts.finishedTexts.length).equals(1);
      check(tts.finishedTexts.single ?? '').isNotEmpty();

      await _until(() => !_lastAssistant(container).isStreaming);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      check(tts.finishedTexts.length).equals(1);
      await _until(() => input.beginCalls == 2);
      expect(
        container.read(chatVoiceModeControllerProvider).phase,
        ChatVoiceModePhase.listening,
      );

      await controller.stop();
    },
  );

  test('unmuting a paused assistant turn resumes its speech', () async {
    final input = _FakeVoiceInputService();
    final tts = _FakeTextToSpeechService()..holdCompletion = true;
    final audioSession = _FakeChatVoiceAudioSessionCoordinator();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(tts),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(audioSession),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    await input.completeCurrent('pause, mute, then resume this response');
    await _until(
      () =>
          container.read(chatVoiceModeControllerProvider).phase ==
          ChatVoiceModePhase.speaking,
    );

    await controller.pause();
    await controller.toggleMute();
    await controller.toggleMute();

    check(container.read(chatVoiceModeControllerProvider).isMuted).isFalse();
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.speaking);
    check(tts.pauseCalls).equals(1);
    check(tts.resumeCalls).equals(1);
    check(audioSession.responseWaitCallIds).deepEquals(<String?>[null, null]);

    await controller.stop();
  });

  test(
    'stop completes every teardown step and ends CallKit after cleanup errors',
    () async {
      final input = _FakeVoiceInputService()
        ..throwOnResponseCaptureFailureCancel = true;
      final tts = _FakeTextToSpeechService()
        ..throwOnStopStreaming = true
        ..throwOnStop = true;
      final callKit = _AvailableCallKitService()..throwOnEnd = true;
      final background = _FakeChatVoiceBackgroundCoordinator()
        ..throwOnStop = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(callKit),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            background,
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(callKit.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      await controller.start(startNewConversation: false);

      await controller.stop();

      check(input.responseCaptureFailureSubscriptionCancelled).isTrue();
      check(audioSession.responseCaptureFailureEvents.hasListener).isFalse();
      check(tts.stopStreamingCalls).equals(1);
      check(tts.stopCalls).equals(1);
      // A stop that throws must still hand the shared engine back to read
      // aloud, which does not belong on the call route.
      check(tts.voiceCallFlags).deepEquals(<bool>[true, false]);
      check(background.stopped).length.equals(1);
      check(background.externalAudioSessionOwners.last).isFalse();
      check(audioSession.deactivateCalls).equals(1);
      check(callKit.endedCallIds).deepEquals(<String>['call-1']);
      check(container.read(chatVoiceModeControllerProvider).phase)
          .equals(ChatVoiceModePhase.ended);
    },
  );

  test(
    'listen failure ignores buffered input and preserves the active chat',
    () async {
      final input = _FakeVoiceInputService()
        ..bufferedErrorWhenIntensityStarts = StateError('recognizer failed')
        ..bufferedFinalWhenIntensityStarts = 'must not be sent after failure';
      final tts = _FakeTextToSpeechService();
      final uncaught = <Object>[];
      final existingConversation = Conversation(
        id: 'existing-chat',
        title: 'Existing chat',
        createdAt: DateTime(2024),
        updatedAt: DateTime(2024),
      );
      late List<ChatMessage> messages;
      late ChatVoiceModeSnapshot snapshot;
      late Conversation? activeConversation;

      await runZonedGuarded(() async {
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(),
            authNavigationStateProvider.overrideWithValue(
              AuthNavigationState.authenticated,
            ),
            selectedModelProvider.overrideWithValue(_model),
            appSettingsProvider.overrideWithValue(const AppSettings()),
            reviewerModeProvider.overrideWithValue(true),
            voiceModeInputProvider.overrideWithValue(input),
            voiceModeSpeechProvider.overrideWithValue(tts),
            voiceCallKitProvider.overrideWithValue(
              _UnavailableCallKitService(),
            ),
            chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
              _FakeChatVoiceBackgroundCoordinator(),
            ),
            voiceAudioSessionProvider.overrideWithValue(
              _FakeChatVoiceAudioSessionCoordinator(),
            ),
          ],
        );
        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        );
        container
            .read(activeConversationProvider.notifier)
            .set(existingConversation);
        await controller.start(startNewConversation: true);
        await _until(
          () =>
              container.read(chatVoiceModeControllerProvider).phase ==
              ChatVoiceModePhase.error,
        );
        await Future<void>.delayed(Duration.zero);

        messages = container.read(chatMessagesProvider);
        snapshot = container.read(chatVoiceModeControllerProvider);
        activeConversation = container.read(activeConversationProvider);
        container.dispose();
        await Future<void>.delayed(Duration.zero);
      }, (error, stackTrace) => uncaught.add(error));

      check(uncaught).isEmpty();
      check(messages).isEmpty();
      check(tts.startedStreaming).isFalse();
      check(snapshot.errorMessage).isNotNull().contains('recognizer failed');
      check(activeConversation?.id).equals(existingConversation.id);
    },
  );

  test('replacement waits for stale teardown and keeps services live', () async {
    final input = _FakeVoiceInputService();
    final staleTtsGate = Completer<void>();
    final tts = _FakeTextToSpeechService()
      ..firstStopStreamingGate = staleTtsGate;
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(tts),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    input.emitError(StateError('old session failure'));
    await _until(() => tts.stopStreamingCalls == 1);

    // Stop invalidates the detached failure. The replacement must not reuse
    // either singleton while the old teardown is still blocked in TTS cleanup.
    final stopFuture = controller.stop();
    final replacementStart = controller.start(startNewConversation: false);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    check(input.beginCalls).equals(1);

    staleTtsGate.complete();
    await stopFuture;
    await replacementStart;

    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.listening);
    check(input.isListening).isTrue();

    await input.completeCurrent('replacement session turn');
    await _until(() => tts.startedStreaming && tts.fedTexts.isNotEmpty);
    check(tts.startedStreaming).isTrue();
    await controller.stop();
  });

  test('recreated controller waits for stale input stop', () async {
    final staleInputGate = Completer<void>();
    final input = _FakeVoiceInputService();
    final container = _callContainer(input);
    addTearDown(container.dispose);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    input.nextStopListeningGate = staleInputGate;
    container.invalidate(chatVoiceModeControllerProvider);
    final replacementController = container.read(
      chatVoiceModeControllerProvider.notifier,
    );
    final replacementStart = replacementController.start(
      startNewConversation: false,
    );
    await _until(() => input.stopCalls == 2);

    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    check(input.beginCalls).equals(1);

    staleInputGate.complete();
    await replacementStart;

    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.listening);
    check(input.isListening).isTrue();
    await replacementController.stop();
  });

  fakeTimeTest('timed-out queued replacement never overlaps stale teardown',
      () async {
    final staleInputGate = Completer<void>();
    final input = _FakeVoiceInputService();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
        chatVoiceModeServiceLifecycleTimeoutProvider.overrideWithValue(
          const Duration(milliseconds: 100),
        ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);

    await controller.start(startNewConversation: false);
    input.nextStopListeningGate = staleInputGate;
    container.invalidate(chatVoiceModeControllerProvider);
    await _until(() => input.stopCalls == 2);

    final replacementController = container.read(
      chatVoiceModeControllerProvider.notifier,
    );
    await replacementController
        .start(startNewConversation: false)
        .timeout(const Duration(seconds: 1));

    check(input.beginCalls).equals(1);
    check(input.isListening).isTrue();
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.error);
    check(container.read(chatVoiceModeControllerProvider).errorMessage)
        .isNotNull()
        .contains('timed out');

    staleInputGate.complete();
    await _until(() => !input.isListening);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    check(input.beginCalls).equals(1);
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.error);

    await replacementController
        .start(startNewConversation: false)
        .timeout(const Duration(seconds: 1));

    check(input.beginCalls).equals(2);
    check(input.isListening).isTrue();
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.listening);
    await replacementController.stop();
  });

  test(
    'provider disposal observes detached lease and audio cleanup errors',
    () async {
      final input = _FakeVoiceInputService();
      final background = _FakeChatVoiceBackgroundCoordinator()
        ..throwOnStop = true
        ..throwWhenReleasingExternalOwner = true;
      final audioSession = _FakeChatVoiceAudioSessionCoordinator()
        ..throwOnDeactivate = true;
      final uncaught = <Object>[];

      await runZonedGuarded(() async {
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(),
            authNavigationStateProvider.overrideWithValue(
              AuthNavigationState.authenticated,
            ),
            selectedModelProvider.overrideWithValue(_model),
            appSettingsProvider.overrideWithValue(const AppSettings()),
            reviewerModeProvider.overrideWithValue(true),
            voiceModeInputProvider.overrideWithValue(input),
            voiceModeSpeechProvider.overrideWithValue(
              _FakeTextToSpeechService(),
            ),
            voiceCallKitProvider.overrideWithValue(
              _UnavailableCallKitService(),
            ),
            chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
              background,
            ),
            voiceAudioSessionProvider.overrideWithValue(audioSession),
          ],
        );

        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        );
        await controller.start(startNewConversation: false);
        container.dispose();
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
      }, (error, stackTrace) => uncaught.add(error));

      check(background.stopped).length.equals(1);
      check(background.externalAudioSessionOwners.last).isFalse();
      check(audioSession.deactivateCalls).equals(1);
      check(uncaught).isEmpty();
    },
  );

  test('provider disposal hands the tts engine back to read aloud', () async {
    final tts = _FakeTextToSpeechService();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        reviewerModeProvider.overrideWithValue(true),
        voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
        voiceModeSpeechProvider.overrideWithValue(tts),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    await controller.start(startNewConversation: false);
    check(tts.voiceCallFlags).deepEquals(<bool>[true]);

    container.dispose();
    await pumpEventQueue();

    // The engine is shared with read-aloud. Left on the call route it speaks
    // out of the earpiece at call volume.
    check(tts.voiceCallFlags).deepEquals(<bool>[true, false]);
  });
  test(
    'CallKit end from the system UI ends the call without re-ending it',
    () async {
      final callKit = _AvailableCallKitService();
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(const AppSettings()),
          voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(callKit),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(callKit.dispose);

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      check(
        await controller.start(
          startNewConversation: false,
          admittedModel: _model,
        ),
      ).equals(ChatVoiceModeStartResult.started);
      check(container.read(chatVoiceModeControllerProvider).activeCallId)
          .equals('call-1');

      // Another call's end is not ours.
      callKit.emit(const VoiceCallKitEnded('other-call'));
      await pumpEventQueue();
      check(container.read(chatVoiceModeControllerProvider).isActive).isTrue();

      callKit.emit(const VoiceCallKitEnded('call-1'));
      await _until(
        () =>
            container.read(chatVoiceModeControllerProvider).phase ==
            ChatVoiceModePhase.ended,
      );
      // The system already ended it; the controller must not end it again.
      check(callKit.endedCallIds).isEmpty();
    },
  );

  group('realtime voice on hold', _realtimeHoldCases);

  group('realtime voice', () {
    late _FakeVoiceInputService input;
    late _RealtimeBridge bridge;
    late _RealtimeAudio audio;

    setUp(() {
      input = _FakeVoiceInputService();
      bridge = _RealtimeBridge();
      audio = _RealtimeAudio();
    });

    ProviderContainer realtimeContainer({
      ChatVoiceSend? send,
      bool offersRealtime = true,
      VoiceCallKitPort? callKit,
      Future<void>? routeFound,
      void Function()? onRouteAsked,
    }) {
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(const AppSettings()),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(
            callKit ?? _UnavailableCallKitService(),
          ),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
          realtimePcmAudioFactoryProvider.overrideWithValue(() => audio),
          if (send != null) chatVoiceSendProvider.overrideWithValue(send),
          realtimeCallRouteResolverProvider.overrideWithValue((
            _, {
            newChat = false,
          }) async {
            onRouteAsked?.call();
            await routeFound;
            return offersRealtime
                ? (bridge: bridge, hermes: null, block: null)
                : (
                    bridge: null,
                    hermes: null,
                    block: RealtimeCallBlock.standardChosen,
                  );
          }),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    for (final released in [true, false]) {
      test('a hold while a realtime call starts leaves nothing behind, '
          '${released ? 'given back' : 'still held'} as its voice comes',
          () async {
        final callKit = _AvailableCallKitService();
        final container = realtimeContainer(callKit: callKit);
        final audioSession = container.read(voiceAudioSessionProvider)
            as _FakeChatVoiceAudioSessionCoordinator;
        // The call is up for the system, and its voice not yet there.
        final setUp = audioSession.bargeInModeGate = Completer<void>();
        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        );
        final phases = <ChatVoiceModePhase>[];
        container.listen(
          chatVoiceModeControllerProvider,
          (_, next) => phases.add(next.phase),
        );
        final starting = controller.start(
          startNewConversation: false,
          admittedModel: _model,
        );
        for (var turn = 0; turn < 5; turn++) {
          await pumpEventQueue();
        }
        void hold(bool isOnHold) => callKit.emit(
          VoiceCallKitHoldChanged('call-1', isOnHold: isOnHold),
        );
        hold(true);
        await pumpEventQueue();
        check(phases.last).equals(ChatVoiceModePhase.paused);
        if (released) hold(false);
        setUp.complete();
        check(await starting).equals(ChatVoiceModeStartResult.started);
        if (!released) hold(false);
        await pumpEventQueue();
        check(phases.last).equals(ChatVoiceModePhase.listening);
        await controller.stop();
      });
    }

    for (final fails in [false, true]) {
    test(
      'a call with a realtime voice talks through it, not turn by turn'
      '${fails ? ', until it fails' : ''}',
      () async {
        final container = realtimeContainer();
        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        );

        final result = await controller.start(
          startNewConversation: false,
          admittedModel: _model,
        );

        check(result).equals(ChatVoiceModeStartResult.started);
        check(input.beginCalls).equals(0);
        check(audio.started).isTrue();
        check(container.read(chatVoiceModeControllerProvider).phase)
            .equals(ChatVoiceModePhase.listening);

        bridge.inbox.add({
          'type': 'conversation.item.input_audio_transcription.completed',
          'item_id': 'item-1',
          'transcript': 'Is it in?',
        });
        await pumpEventQueue();
        check(container.read(chatVoiceModeControllerProvider).transcript)
            .equals('Is it in?');

        for (final event in [
          {
            'type': 'response.created',
            'response': {'id': 'r', 'metadata': {'input_item_id': 'item-1'}},
          },
          {
            'type': 'response.output_audio_transcript.done',
            'response_id': 'r',
            'item_id': 'speech-1', 'transcript': 'It is.',
          },
          {'type': 'response.done', 'response': {'id': 'r', 'status': 'completed'}},
        ]) {
          bridge.inbox.add(event);
        }
        await pumpEventQueue();
        final answered = container.read(chatVoiceModeControllerProvider);
        check(answered.assistantPreview).equals('It is.');
        check(answered.answeredByVoice).isTrue();

        await controller.toggleMute();
        check(container.read(chatVoiceModeControllerProvider).isMuted).isTrue();
        check(audio.captureEnabled).equals(false);

        fails ? bridge.inbox.add({'type': 'response.created'}) : await controller.stop();
        await pumpEventQueue();
        check(bridge.wasClosed).isTrue();
        check(audio.stopped).isTrue();
        final over = container.read(chatVoiceModeControllerProvider);
        check(over.isActive).isFalse();
        check(over.answeredByVoice).isFalse();
      },
    );
    }

    test('a realtime call names the work its model does, says what it missed, '
        'and stops it on request', () => fakeAsync((time) {
      // What is handed to the chat stays on its way there.
      final container = realtimeContainer(
        send: (
          ref, text, {
          toolIds, contextAttachments, isVoiceMode = false,
          voice, onAssistantPlaceholderCreated, agreed,
        }) => Completer<void>().future,
      );
      final controller = container.read(chatVoiceModeControllerProvider.notifier);
      unawaited(
        controller.start(startNewConversation: false, admittedModel: _model),
      );
      time.flushMicrotasks();
      ChatVoiceModeSnapshot shown() =>
          container.read(chatVoiceModeControllerProvider);
      void says(String item, {bool passesOn = false}) {
        [
          {
            'type': 'conversation.item.input_audio_transcription.completed',
            'item_id': item, 'transcript': item,
          },
          {
            'type': 'response.created',
            'response': {'id': 'r-$item', 'metadata': {'input_item_id': item}},
          },
          if (passesOn)
            {
              'type': 'response.output_item.done', 'response_id': 'r-$item',
              'item': {
                'type': 'function_call', 'status': 'completed',
                'name': 'generate_chat_completion',
                'call_id': 'call-$item', 'arguments': '{"request":"x"}',
              },
            },
          {'type': 'response.done', 'response': {'id': 'r-$item', 'status': 'completed'}},
        ].forEach(bridge.inbox.add);
        time.elapse(const Duration(milliseconds: 1));
      }

      says('Clean up my notes', passesOn: true);
      check(shown().canStopWork).isTrue();
      check(shown().modelMissedWords).isFalse();
      says('No, stop');
      check(shown().modelMissedWords).isTrue();
      final request = shown().workRequest!;
      for (final (asked, stopped) in [(request + 1, false), (request, true)]) {
        unawaited(controller.stopWork(asked));
        time.elapse(const Duration(seconds: 1));
        check(shown().stoppingWork).equals(stopped);
        time.elapse(stopAnswerWait);
        check(shown().stoppingWork).isFalse();
        check(shown().canStopWork).equals(!stopped);
        check(shown().workRequest).equals(stopped ? null : request);
        check(shown().modelMissedWords).equals(!stopped);
      }
      check(shown().isActive).isTrue();
      unawaited(controller.stop());
      time.elapse(const Duration(seconds: 1));
    }));

    test(
      'a realtime call follows its own chat and ends when another opens',
      () {
        // The first turn of a call started without a chat creates one.
        check(realtimeCallChatAfter(null, 'local:new', createdByCall: true))
            .equals((ends: false, chatId: 'local:new'));
        // A new chat gets its server id in place.
        check(realtimeCallChatAfter('local:new', 'chat-1', remapped: true))
            .equals((ends: false, chatId: 'chat-1'));
        check(realtimeCallChatAfter('chat-1', 'chat-1'))
            .equals((ends: false, chatId: 'chat-1'));
        check(realtimeCallChatAfter('chat-1', 'chat-2').ends).isTrue();
        check(realtimeCallChatAfter('chat-1', null).ends).isTrue();
        check(realtimeCallChatAfter('direct-local:a', 'direct-local:b').ends)
            .isTrue();
        // A chat the user opens is not the call's, even before it has one.
        check(realtimeCallChatAfter(null, 'chat-2').ends).isTrue();
        check(realtimeCallChatAfter('local:new', 'chat-2').ends).isTrue();
      },
    );

    test('opening another chat ends a realtime call', () async {
      // Direct chats, which this container keeps open.
      Conversation chat(String id) => Conversation(
        id: id,
        title: 'Chat',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: const {'backend': kDirectTransport},
      );
      final container = realtimeContainer();
      final active = container.read(activeConversationProvider.notifier)
        ..set(chat('direct-local:a'));
      await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false, admittedModel: _model);
      check(container.read(chatVoiceModeControllerProvider).isActive).isTrue();

      active.set(chat('direct-local:b'));
      await _until(
        () => !container.read(chatVoiceModeControllerProvider).isActive,
      );
      check(bridge.wasClosed).isTrue();
    });

    test('hanging up while it connects ends the call at once', () async {
      bridge.opening = Completer<void>();
      final container = realtimeContainer();
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      final starting = controller.start(
        startNewConversation: false,
        admittedModel: _model,
      );
      await _until(() => audio.started);
      final stopping = controller.stop();
      await pumpEventQueue();

      // Ended before the start queued ahead of the stop finished.
      check(bridge.wasClosed).isTrue();
      check(audio.stopped).isTrue();
      check(await starting).equals(ChatVoiceModeStartResult.cancelled);
      await stopping;
      check(container.read(chatVoiceModeControllerProvider).isActive).isFalse();
    });

    test(
      'ending it from the system call UI while it connects ends it at once',
      () async {
        bridge.opening = Completer<void>();
        final callKit = _AvailableCallKitService();
        addTearDown(callKit.dispose);
        final container = realtimeContainer(callKit: callKit);
        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        );

        final starting = controller.start(
          startNewConversation: false,
          admittedModel: _model,
        );
        await audio.startedEvent.future;
        callKit.emit(const VoiceCallKitEnded('call-1'));
        await pumpEventQueue();

        check(bridge.wasClosed).isTrue();
        check(audio.stopped).isTrue();
        check(await starting).equals(ChatVoiceModeStartResult.cancelled);
        // The controller settles as no longer active.
        final ended = Completer<void>();
        final watch = container.listen(chatVoiceModeControllerProvider, (
          _,
          next,
        ) {
          if (!next.isActive && !ended.isCompleted) ended.complete();
        }, fireImmediately: true);
        addTearDown(watch.close);
        await ended.future;
        // The system ended the call; it is not ended again.
        check(callKit.endedCallIds).isEmpty();
      },
    );

    test('unmuting a paused call brings its answers back', () async {
      final container = realtimeContainer();
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      await controller.start(
        startNewConversation: false,
        admittedModel: _model,
      );
      await controller.pause();
      await controller.toggleMute();

      bridge.inbox.add({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-1',
        'transcript': 'Hello',
      });
      await pumpEventQueue();

      check(bridge.sent).any(
        (it) => it.deepEquals({'type': 'bridge.respond', 'item_id': 'item-1'}),
      );
      await controller.stop();
    });

    test(
      'a chat opened right after the call is asked for cancels it',
      () async {
        Conversation chat(String id) => Conversation(
          id: id,
          title: 'Chat',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
          metadata: const {'backend': kDirectTransport},
        );
        final container = realtimeContainer();
        final active = container.read(activeConversationProvider.notifier)
          ..set(chat('direct-local:a'));

        final starting = container
            .read(chatVoiceModeControllerProvider.notifier)
            .start(startNewConversation: false, admittedModel: _model);
        active.set(chat('direct-local:b'));

        check(await starting).equals(ChatVoiceModeStartResult.cancelled);
        check(bridge.opened).isFalse();
      },
    );

    test('a chat opened while the call sets up cancels it', () async {
      // Direct chats, which this container keeps open.
      Conversation chat(String id) => Conversation(
        id: id,
        title: 'Chat',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: const {'backend': kDirectTransport},
      );
      final routeFound = Completer<void>();
      var routeAsked = false;
      final container = realtimeContainer(
        routeFound: routeFound.future,
        onRouteAsked: () => routeAsked = true,
      );
      final active = container.read(activeConversationProvider.notifier)
        ..set(chat('direct-local:a'));

      final starting = container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false, admittedModel: _model);
      await _until(() => routeAsked);
      active.set(chat('direct-local:b'));
      routeFound.complete();

      check(await starting).equals(ChatVoiceModeStartResult.cancelled);
      check(bridge.opened).isFalse();
      check(container.read(chatVoiceModeControllerProvider).isActive).isFalse();
    });

    test('a realtime voice that cannot start says why', () async {
      bridge.refusal = 'Call permission denied';
      final container = realtimeContainer();

      final result = await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false, admittedModel: _model);

      check(result).equals(ChatVoiceModeStartResult.failed);
      final snapshot = container.read(chatVoiceModeControllerProvider);
      check(snapshot.errorKind).equals(ChatVoiceModeError.message);
      check(snapshot.errorMessage).equals('Call permission denied');
    });

    test('without a realtime voice the call is turn by turn', () async {
      final container = realtimeContainer(offersRealtime: false);
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );

      await controller.start(
        startNewConversation: false,
        admittedModel: _model,
      );

      check(input.beginCalls).isGreaterThan(0);
      check(audio.started).isFalse();
      await controller.stop();
    });
  });

  group('in a chat session scope', () {
    test(
      "a call admits the scope's model and sends through the host's send",
      () async {
        final input = _FakeVoiceInputService()..localSttAvailable = true;
        final tts = _FakeTextToSpeechService();
        final parent = ProviderContainer(
          overrides: [
            appSettingsProvider.overrideWithValue(const AppSettings()),
            reviewerModeProvider.overrideWithValue(true),
            appDatabaseProvider.overrideWith((ref) => null),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            voiceModeInputProvider.overrideWithValue(input),
            voiceModeSpeechProvider.overrideWithValue(tts),
            voiceCallKitProvider.overrideWithValue(
              _UnavailableCallKitService(),
            ),
            chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
              _FakeChatVoiceBackgroundCoordinator(),
            ),
            voiceAudioSessionProvider.overrideWithValue(
              _FakeChatVoiceAudioSessionCoordinator(),
            ),
          ],
        );
        addTearDown(parent.dispose);
        final sent = Completer<(String, bool)>();
        late final ChatSessionScope scope;
        scope = ChatSessionScope.open(
          parent,
          overrides: [
            chatVoiceSendProvider.overrideWithValue((
              ref,
              text, {
              toolIds,
              contextAttachments,
              isVoiceMode = false,
              voice,
              onAssistantPlaceholderCreated, agreed,
            }) async {
              sent.complete((text, isVoiceMode));
            }),
          ],
        );
        addTearDown(scope.dispose);
        scope.container.read(selectedModelProvider.notifier).set(_model);

        // The root has no model; the scope's call is admitted with its own.
        check(parent.read(voiceCallEligibilityProvider).canStart).isFalse();
        check(scope.container.read(voiceCallEligibilityProvider).model?.id)
            .equals(_model.id);
        check(
          identical(
            scope.container.read(chatVoiceModeControllerProvider.notifier),
            parent.read(chatVoiceModeControllerProvider.notifier),
          ),
        ).isFalse();

        final result = await scope.container
            .read(chatVoiceModeControllerProvider.notifier)
            .start(startNewConversation: false);
        check(result).equals(ChatVoiceModeStartResult.started);
        check(parent.read(chatVoiceModeControllerProvider).phase)
            .equals(ChatVoiceModePhase.idle);

        await input.completeCurrent('hello from the scope');
        final (text, isVoiceMode) = await sent.future;
        check(text).equals('hello from the scope');
        check(isVoiceMode).isTrue();
        await scope.container
            .read(chatVoiceModeControllerProvider.notifier)
            .stop();
      },
    );

    test('a call in one chat keeps the shared microphone; another chat\'s '
        'call waits its turn, and a refused one claims nothing', () async {
      final input = _FakeVoiceInputService()..localSttAvailable = true;
      final tts = _FakeTextToSpeechService();
      final audioSession = _FakeChatVoiceAudioSessionCoordinator();
      final parent = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(const AppSettings()),
          reviewerModeProvider.overrideWithValue(true),
          appDatabaseProvider.overrideWith((ref) => null),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(tts),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(audioSession),
        ],
      );
      addTearDown(parent.dispose);
      ChatSessionScope scopeWith({Model? model}) {
        final scope = ChatSessionScope.open(parent);
        addTearDown(scope.dispose);
        if (model != null) {
          scope.container.read(selectedModelProvider.notifier).set(model);
        }
        return scope;
      }

      final a = scopeWith(model: _model);
      final b = scopeWith(model: _model);
      final none = scopeWith();
      check(
        await a.container
            .read(chatVoiceModeControllerProvider.notifier)
            .start(startNewConversation: false),
      ).equals(ChatVoiceModeStartResult.started);
      check(input.listening).isTrue();
      final stopsBefore = input.stopCalls;

      check(
        await b.container
            .read(chatVoiceModeControllerProvider.notifier)
            .start(startNewConversation: false),
      ).equals(ChatVoiceModeStartResult.alreadyActive);
      check(input.listening).isTrue();
      check(input.stopCalls).equals(stopsBefore);

      // No model: not admitted, so stopping or closing it gives back nothing
      // it lacks: A's call keeps the session, the input and the engine.
      final flagsBefore = List<bool>.of(tts.voiceCallFlags);
      final ttsStopsBefore = tts.stopCalls;
      await none.container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false);
      await none.container
          .read(chatVoiceModeControllerProvider.notifier)
          .stop();
      none.dispose();
      b.dispose();
      await pumpEventQueue();
      check(audioSession.deactivateCalls).equals(0);
      check(input.listening).isTrue();
      check(tts.voiceCallFlags).deepEquals(flagsBefore);
      check(tts.stopCalls).equals(ttsStopsBefore);

      // Once the first call is over, another chat may call.
      await a.container.read(chatVoiceModeControllerProvider.notifier).stop();
      final c = scopeWith(model: _model);
      check(
        await c.container
            .read(chatVoiceModeControllerProvider.notifier)
            .start(startNewConversation: false),
      ).equals(ChatVoiceModeStartResult.started);
      await c.container.read(chatVoiceModeControllerProvider.notifier).stop();
    });
  });
}

const _usableHermesConfig = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example/v1',
  apiKey: 'hermes-key',
);

final _directProfile = DirectConnectionProfile(
  id: 'voice-direct-profile',
  name: 'Voice Direct',
  adapterKey: 'ollama',
  baseUrl: 'http://localhost:11434',
);

class _FixedHermesConfig extends HermesConfigController {
  _FixedHermesConfig(this._config);

  final HermesConfig _config;

  @override
  HermesConfig build() => _config;
}

class _DirectDiscoverySignal extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

class _FixedDirectDiscovery extends DirectModelDiscoveryController {
  _FixedDirectDiscovery(this.model);

  final Model model;

  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: [model]);
}

class _NullSelectedModel extends SelectedModel {
  @override
  Model? build() => null;
}

class _SeededSelectedModel extends SelectedModel {
  _SeededSelectedModel(this._model);

  final Model _model;

  @override
  Model build() => _model;
}

class _IgnoringSelectedModel extends _NullSelectedModel {
  @override
  void set(Model? model, {bool allowHidden = false}) {}
}

class _FixedModels extends Models {
  _FixedModels(this._models);

  final List<Model> _models;

  @override
  Future<List<Model>> build() async => _models;
}

class _FakeOptimizedStorageService extends Fake
    implements OptimizedStorageService {}

class _ManualModelSelection extends IsManualModelSelection {
  @override
  bool build() => true;
}

class _HermesPreferredBackend extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.hermes;
}

class _DirectPreferredBackend extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.direct;
}

class _OwuiPreferredBackend extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

class _HydratingHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() =>
      const HermesConfig(enabled: true, baseUrl: 'https://hermes.example/v1');

  void finishHydration() {
    state = _usableHermesConfig;
  }
}

class _LoadingHermesSecrets extends HermesSecretsLoading {
  @override
  bool build() => true;
}

class _SettledHermesSecrets extends HermesSecretsLoading {
  @override
  bool build() => false;
}

class _FakeTextToSpeechService implements VoiceModeSpeech {
  _FakeTextToSpeechService();

  final _events = StreamController<TtsEvent>.broadcast();
  final fedTexts = <String>[];
  final finishedTexts = <String?>[];
  final asides = <String>[];
  final voiceCallFlags = <bool>[];
  bool startedStreaming = false;
  bool holdCompletion = false;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopStreamingCalls = 0;
  int stopCalls = 0;
  bool throwOnStopStreaming = false;
  bool throwOnStop = false;
  Completer<void>? firstStopStreamingGate;
  Completer<void>? resumeGate;
  Completer<void>? startStreamingGate;

  /// Holds the next stop; one after it answers at once, as the engine does.
  Completer<void>? stopGate;
  Completer<void>? nextFinishGate;
  bool _didStart = false;

  @override
  Stream<TtsEvent> get events => _cancelledInZone(_events.stream);

  @override
  void setVoiceCallActive(bool active) {
    voiceCallFlags.add(active);
  }

  @override
  List<String> splitReplyForSpeech(String text) {
    return text
        .split(RegExp(r'(?<=[.!?])\s+|\n+'))
        .map((chunk) => chunk.trim())
        .where((chunk) => chunk.isNotEmpty)
        .toList(growable: false);
  }

  @override
  Future<bool> initialize({
    String? deviceVoice,
    String? serverVoice,
    double speed = 1.0,
    double pitch = 1.0,
    double volume = 1.0,
    TtsEngine engine = TtsEngine.device,
  }) async {
    return true;
  }

  @override
  Future<void> startStreamingTts({bool again = false, Object? speaker}) async {
    await startStreamingGate?.future;
    startedStreaming = true;
    _didStart = false;
  }

  @override
  Future<void> feedStreamingText(String accumulatedText) async {
    fedTexts.add(accumulatedText);
    if (!_didStart && accumulatedText.trim().isNotEmpty) {
      _didStart = true;
      _events.add(const TtsStarted());
    }
  }

  @override
  Future<void> sayAside(String text) async => asides.add(text);

  @override
  Future<void> finishStreamingTts({String? finalText}) async {
    finishedTexts.add(finalText);
    final gate = nextFinishGate;
    nextFinishGate = null;
    await gate?.future;
    if (holdCompletion) {
      return;
    }
    _events.add(const TtsCompleted());
  }

  @override
  Future<void> stopStreamingTts() async {
    stopStreamingCalls += 1;
    if (stopStreamingCalls == 1) {
      await firstStopStreamingGate?.future;
    }
    startedStreaming = false;
    if (throwOnStopStreaming) {
      throw StateError('stop streaming TTS failed');
    }
  }

  @override
  Future<void> pause() async {
    pauseCalls += 1;
    _events.add(const TtsPaused());
  }

  @override
  Future<void> resume() async {
    resumeCalls += 1;
    await resumeGate?.future;
    _events.add(const TtsResumed());
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    startedStreaming = false;
    final gate = stopGate;
    stopGate = null;
    await gate?.future;
    if (throwOnStop) {
      throw StateError('stop TTS failed');
    }
  }

  void emitError(String message) {
    _events.add(TtsError(message));
  }

  void emitCompleted() {
    _events.add(const TtsCompleted());
  }

  void emitResumed() => _events.add(const TtsResumed());

  void emitStarted() {
    _events.add(const TtsStarted());
  }

  void emitChunkStarted(int index) {
    _events.add(TtsChunkStarted(index));
  }

  void emitWordProgress(int start, int end) {
    _events.add(TtsWordProgress(start, end));
  }
}

class _UnavailableCallKitService extends UnavailableVoiceCallKit {}

class _AvailableCallKitService implements VoiceCallKitPort {
  final _events = StreamController<VoiceCallKitEvent>.broadcast();
  final connectedCallIds = <String>[];
  final endedCallIds = <String>[];
  bool throwOnEnd = false;

  @override
  bool get isAvailable => true;

  @override
  Stream<VoiceCallKitEvent> get events => _cancelledInZone(_events.stream);

  void emit(VoiceCallKitEvent event) => _events.add(event);

  @override
  Future<void> checkAndCleanActiveCalls() async {}

  @override
  Future<void> requestPermissions() async {}

  @override
  Future<String?> startOutgoingVoiceCall({
    required String calleeName,
    required String handle,
  }) async {
    return 'call-1';
  }

  @override
  Future<void> markCallConnected(String id) async {
    connectedCallIds.add(id);
  }

  @override
  Future<void> endCall(String id) async {
    endedCallIds.add(id);
    if (throwOnEnd) {
      throw StateError('CallKit end failed');
    }
  }

  Future<void> dispose() => _events.close();
}

class _FakeChatVoiceBackgroundCoordinator implements VoiceBackgroundPort {
  final started = <({String leaseId, bool requiresMicrophone})>[];
  final stopped = <String>[];
  final externalAudioSessionOwners = <bool>[];
  int keepAliveCalls = 0;
  Completer<void>? keepingAlive;
  Completer<void>? starting;
  bool throwOnStop = false;
  bool throwWhenReleasingExternalOwner = false;

  @override
  Future<void> startVoiceLease({
    required String leaseId,
    required bool requiresMicrophone,
  }) async {
    started.add((leaseId: leaseId, requiresMicrophone: requiresMicrophone));
    await starting?.future;
  }

  @override
  Future<void> stopVoiceLease(String leaseId) async {
    stopped.add(leaseId);
    if (throwOnStop) {
      throw StateError('background lease stop failed');
    }
  }

  @override
  Future<bool> keepAlive() async {
    await keepingAlive?.future;
    keepAliveCalls += 1;
    return true;
  }

  @override
  Future<void> setExternalAudioSessionOwner(bool isExternal) async {
    externalAudioSessionOwners.add(isExternal);
    if (!isExternal && throwWhenReleasingExternalOwner && started.isNotEmpty) {
      throw StateError('external audio owner release failed');
    }
  }
}

class _IosVoiceModePlatform implements VoiceModePlatformPort {
  const _IosVoiceModePlatform();

  @override
  bool get isIOS => true;
  @override
  bool get isAndroid => false;
  @override
  Future<void> requestCallRoutingPermission() async {}
}

class _FakeChatVoiceAudioSessionCoordinator implements VoiceAudioSessionPort {
  int listeningCalls = 0;
  int speakingCalls = 0;

  /// The speaking passes that asked for voice chat, which [speakingCalls]
  /// counts too.
  int bargeInSpeakingCalls = 0;
  int deactivateCalls = 0;
  int defaultRouteCalls = 0;
  bool throwOnDeactivate = false;
  bool throwOnResponseWaitBegin = false;
  bool throwOnResponseWaitEnd = false;
  bool defaultsToSpeakerphone = false;
  final speakerphoneCalls = <bool>[];
  final registeredCallIds = <String>[];
  final responseWaitCallIds = <String?>[];
  int responseWaitEndCalls = 0;
  bool responseWaitCapturing = false;
  Completer<void>? nextResponseWaitGate;
  Completer<void>? nextResponseWaitEndGate;
  int _responseWaitRequest = 0;
  bool speakerphoneRouteApplies = true;
  final routeChanges = StreamController<bool>.broadcast();
  final responseCaptureFailureEvents = StreamController<Object>.broadcast();

  @override
  Stream<bool> get speakerphoneRouteChanges =>
      _cancelledInZone(routeChanges.stream);

  @override
  Stream<Object> get responseCaptureFailures =>
      _cancelledInZone(responseCaptureFailureEvents.stream);

  final interruptionEvents = StreamController<bool>.broadcast();

  @override
  Stream<bool> get interruptions =>
      _cancelledInZone(interruptionEvents.stream);

  void emitResponseCaptureFailure(Object error) {
    responseCaptureFailureEvents.add(error);
  }

  void emitResponseCaptureStreamError(Object error) {
    responseCaptureFailureEvents.addError(error);
  }

  @override
  Future<void> applyDefaultSpeakerphoneRoute() async {
    defaultRouteCalls += 1;
  }

  Completer<void>? speakerphoneGate;
  Completer<void>? bargeInModeGate;

  @override
  Future<bool> setSpeakerphoneEnabled(bool enabled) async {
    speakerphoneCalls.add(enabled);
    await speakerphoneGate?.future;
    return speakerphoneRouteApplies;
  }

  @override
  Future<void> configureForListening() async {
    listeningCalls += 1;
    // The real coordinator only announces the default once a configure pass has
    // moved the route, so the fake announces it from the same place.
    if (defaultsToSpeakerphone && !routeChanges.isClosed) {
      defaultsToSpeakerphone = false;
      routeChanges.add(true);
    }
  }

  @override
  Future<void> configureForSpeaking() async {
    speakingCalls += 1;
  }

  @override
  Future<void> configureForBargeInSpeaking() async {
    speakingCalls += 1;
    bargeInSpeakingCalls += 1;
    await bargeInModeGate?.future;
  }

  @override
  Future<void> setActiveCallKitCallId(String callId) async {
    registeredCallIds.add(callId);
  }

  @override
  Future<void> beginResponseWaitCapture({String? callKitCallId}) async {
    responseWaitCallIds.add(callKitCallId);
    if (throwOnResponseWaitBegin) {
      throw StateError('response-wait capture failed');
    }
    final request = ++_responseWaitRequest;
    final gate = nextResponseWaitGate;
    nextResponseWaitGate = null;
    await gate?.future;
    // As the iPhone: an end or a later begin fails one still under way.
    if (request != _responseWaitRequest) {
      throw StateError('response-wait capture was replaced');
    }
    responseWaitCapturing = true;
  }

  @override
  Future<void> endResponseWaitCapture() async {
    responseWaitEndCalls += 1;
    responseWaitCapturing = false;
    ++_responseWaitRequest;
    if (throwOnResponseWaitEnd) throw TimeoutException('still capturing');
    final gate = nextResponseWaitEndGate;
    nextResponseWaitEndGate = null;
    await gate?.future;
  }

  @override
  Future<void> deactivate() async {
    deactivateCalls += 1;
    if (throwOnDeactivate) {
      throw StateError('audio session deactivation failed');
    }
  }

  Future<void> dispose() async {
    await routeChanges.close();
    await responseCaptureFailureEvents.close();
  }
}

class _FailingCancelStream<T> extends Stream<T> {
  _FailingCancelStream(this._source, this._onCancel);

  final Stream<T> _source;
  final void Function() _onCancel;

  @override
  StreamSubscription<T> listen(
    void Function(T event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _FailingCancelSubscription<T>(
      _source.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      ),
      _onCancel,
    );
  }
}

class _FailingCancelSubscription<T> implements StreamSubscription<T> {
  _FailingCancelSubscription(this._delegate, this._onCancel);

  final StreamSubscription<T> _delegate;
  final void Function() _onCancel;

  @override
  Future<void> cancel() async {
    await _delegate.cancel();
    _onCancel();
    throw StateError('response capture failure cancellation failed');
  }

  @override
  void onData(void Function(T data)? handleData) =>
      _delegate.onData(handleData);

  @override
  void onError(Function? handleError) => _delegate.onError(handleError);

  @override
  void onDone(void Function()? handleDone) => _delegate.onDone(handleDone);

  @override
  void pause([Future<void>? resumeSignal]) => _delegate.pause(resumeSignal);

  @override
  void resume() => _delegate.resume();

  @override
  bool get isPaused => _delegate.isPaused;

  @override
  Future<E> asFuture<E>([E? futureValue]) => _delegate.asFuture<E>(futureValue);
}

class _VoiceSocketTestController extends Notifier<SocketService?> {
  @override
  SocketService? build() => null;

  void set(SocketService? socket) => state = socket;
}

ChatMessage _lastAssistant(ProviderContainer container) => container
    .read(chatMessagesProvider)
    .lastWhere((message) => message.role == 'assistant');

/// Sends to a model that never answers. The reviewer model streams on a real
/// timer, so its first words could start speech at any point in a test.
Future<void> _sendUnanswered(
  dynamic ref,
  String text, {
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  bool isVoiceMode = false,
  ChatSendVoiceContext? voice,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated, Object? agreed,
}) async {}

ProviderContainer _callContainer(
  _FakeVoiceInputService input, [
  VoiceCallKitPort? callKit,
  VoiceModeSpeech? speech,
  ChatVoiceSend? send,
  AppSettings settings = const AppSettings(),
  VoiceBackgroundPort? background,
  String language = 'en',
]) => ProviderContainer(
  overrides: [
    coreStringsLocaleProvider.overrideWithValue(language),
    if (send != null) chatVoiceSendProvider.overrideWithValue(send),
    ...openWebUiStorageOpenOverrides(),
    authNavigationStateProvider.overrideWithValue(
      AuthNavigationState.authenticated,
    ),
    reviewerModeProvider.overrideWithValue(true),
    selectedModelProvider.overrideWithValue(_model),
    appSettingsProvider.overrideWithValue(settings),
    voiceModeInputProvider.overrideWithValue(input),
    voiceModeSpeechProvider.overrideWithValue(
      speech ?? _FakeTextToSpeechService(),
    ),
    voiceCallKitProvider.overrideWithValue(
      callKit ?? _UnavailableCallKitService(),
    ),
    chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
      background ?? _FakeChatVoiceBackgroundCoordinator(),
    ),
    voiceAudioSessionProvider.overrideWithValue(
      _FakeChatVoiceAudioSessionCoordinator(),
    ),
    uiRequestPortProvider.overrideWithValue(_OpenDialogs()),
  ],
);

/// A barge-in call on the reviewer model whose first reply has finished
/// streaming. Playback is left to the test.
Future<_BargeInCall> _startBargeInCall() async {
  final input = _FakeVoiceInputService()..nativeLocalStt = true;
  final tts = _FakeTextToSpeechService()..holdCompletion = true;
  late final _BargeInCall call;
  final container = ProviderContainer(
    overrides: [
      ...openWebUiStorageOpenOverrides(),
      authNavigationStateProvider.overrideWithValue(
        AuthNavigationState.authenticated,
      ),
      selectedModelProvider.overrideWithValue(_model),
      appSettingsProvider.overrideWithValue(
        const AppSettings(voiceBargeInEnabled: true),
      ),
      reviewerModeProvider.overrideWithValue(true),
      voiceModeInputProvider.overrideWithValue(input),
      voiceModeSpeechProvider.overrideWithValue(tts),
      stopGenerationProvider.overrideWithValue(() {
        call.stopGenerationCalls += 1;
      }),
      voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
      chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
        _FakeChatVoiceBackgroundCoordinator(),
      ),
      voiceAudioSessionProvider.overrideWithValue(
        _FakeChatVoiceAudioSessionCoordinator(),
      ),
    ],
  );
  addTearDown(container.dispose);
  call = _BargeInCall(container, input, tts);

  await call.controller.start(startNewConversation: false);
  await input.completeCurrent('first assistant turn', close: false);
  await _until(() => tts.finishedTexts.isNotEmpty);
  return call;
}

final class _BargeInCall {
  _BargeInCall(this.container, this.input, this.tts);

  final ProviderContainer container;
  final _FakeVoiceInputService input;
  final _FakeTextToSpeechService tts;
  int stopGenerationCalls = 0;

  ChatVoiceModeController get controller =>
      container.read(chatVoiceModeControllerProvider.notifier);

  ChatVoiceModeSnapshot get state =>
      container.read(chatVoiceModeControllerProvider);

  List<String> get userMessages => container
      .read(chatMessagesProvider)
      .where((message) => message.role == 'user')
      .map((message) => message.content)
      .toList();

  /// The reply's sentences, as speech plays them.
  List<String> get replyChunks =>
      tts.splitReplyForSpeech(state.assistantPreview);
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 300; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw StateError('Condition was not met.');
}
