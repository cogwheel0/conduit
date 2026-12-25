part of 'chat_voice_mode_controller_test.dart';

/// Answers what a handover reads of the account.
final class _Harbor implements HttpClientAdapter {
  /// What an answer waits for.
  Completer<void>? gate;
  final asked = Completer<void>();
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!asked.isCompleted) asked.complete();
    await gate?.future;
    return ResponseBody.fromString(
      '{"ui": {}}',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A call on the account's model in a temporary chat a Direct model answered,
/// after the person's yes: it takes the chat along once it listens.
void _earlierMessagesCases() {
  const chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';

  for (final (what, refuse, starts)
      in <
        (
          String,
          void Function(ProviderContainer, _FakeVoiceInputService, _Harbor),
          bool,
        )
      >[
        ('listens', (_, _, _) {}, true),
        (
          'does not get the microphone, which dictation has',
          (container, _, _) => container
              .read(recorderOwnershipProvider)
              .acquire(RecorderUse.dictation, Object()),
          false,
        ),
        (
          'may not use the microphone',
          (_, input, _) => input.permissionsGranted = false,
          false,
        ),
        (
          'is hung up while the server has not answered yet',
          (container, _, harbor) {
            harbor.gate = Completer<void>();
            unawaited(
              harbor.asked.future.then(
                (_) => container
                    .read(chatVoiceModeControllerProvider.notifier)
                    .stop(),
              ),
            );
          },
          false,
        ),
        (
          'waited for the server until its time was up',
          (_, _, harbor) => harbor.gate = Completer<void>(),
          false,
        ),
      ]) {
    final timesOut = what.endsWith('time was up');
    test('a call that $what ${starts ? 'takes' : 'leaves'} the temporary chat '
        'it was agreed to for', () async {
      final input = _FakeVoiceInputService();
      final harbor = _Harbor();
      final sent = <EarlierMessagesYes?>[];
      const server = ServerConfig(
        id: 'harbor',
        name: 'Harbor',
        url: 'https://harbor.example.test',
      );
      final api = ApiService(
        serverConfig: server,
        workerManager: WorkerManager(),
      );
      api.dio
        ..httpClientAdapter = harbor
        ..interceptors.clear();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          activeServerProvider.overrideWith((_) async => server),
          serverConfigsProvider.overrideWith((_) async => const [server]),
          apiServiceProvider.overrideWithValue(api),
          socketServiceProvider.overrideWithValue(null),
          selectedModelProvider.overrideWithValue(_model),
          appSettingsProvider.overrideWithValue(const AppSettings()),
          voiceModeInputProvider.overrideWithValue(input),
          voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
          voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
          if (timesOut)
            chatVoiceModeServiceLifecycleTimeoutProvider.overrideWithValue(
              Duration.zero,
            ),
          chatVoiceSendProvider.overrideWithValue((
            ref,
            text, {
            toolIds,
            contextAttachments,
            isVoiceMode = false,
            voice,
            onAssistantPlaceholderCreated,
            agreed,
          }) async {
            sent.add(agreed);
          }),
          chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
            _FakeChatVoiceBackgroundCoordinator(),
          ),
          voiceAudioSessionProvider.overrideWithValue(
            _FakeChatVoiceAudioSessionCoordinator(),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(activeServerProvider.future);
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set(server.id);
      final asked = [
        ChatMessage(
          id: 'q1',
          role: 'user',
          content: 'Any herons?',
          timestamp: DateTime.utc(2026),
        ),
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: 'Two.',
          timestamp: DateTime.utc(2026),
          metadata: const {'transport': 'direct', 'parentId': 'q1'},
        ),
      ];
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: chatId,
              title: 'Herons',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: asked,
              metadata: const {'backend': 'direct'},
            ),
          );
      refuse(container, input, harbor);

      final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
      final result = await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(
            startNewConversation: false,
            admittedModel: _model,
            agreed: yes,
          );

      check(result == ChatVoiceModeStartResult.started).equals(starts);
      if (harbor.gate case final gate?) {
        check(result).equals(
          timesOut
              ? ChatVoiceModeStartResult.failed
              : ChatVoiceModeStartResult.cancelled,
        );
        // The server answers after all: nothing starts any more.
        gate.complete();
        await pumpEventQueue();
        check(container.read(recorderOwnershipProvider).use).isNull();
        check(container.read(chatVoiceModeControllerProvider).isActive)
            .isFalse();
      }
      final open = container.read(activeConversationProvider)!;
      check(open.id == chatId).equals(!starts);
      check(open.messages.map((message) => message.content))
          .deepEquals(['Any herons?', 'Two.']);
      check(earlierMessagesNotSent(container) == null).equals(starts);
      if (starts) {
        await input.completeCurrent('And egrets?', close: false);
        await pumpEventQueue();
        check(sent).deepEquals([yes]);
      }
    });
  }
}
