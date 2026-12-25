part of 'chat_voice_mode_controller_test.dart';

/// Answers what a handover reads of the account.
final class _Harbor implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{"ui": {}}',
    200,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// A call on the account's model in a temporary chat a Direct model answered,
/// after the person's yes: it takes the chat along once it listens.
void _earlierMessagesCases() {
  const chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';

  for (final (what, refuse, starts) in <(
    String,
    void Function(ProviderContainer, _FakeVoiceInputService),
    bool,
  )>[
    ('listens', (_, _) {}, true),
    (
      'does not get the microphone, which dictation has',
      (container, _) => container
          .read(recorderOwnershipProvider)
          .acquire(RecorderUse.dictation, Object()),
      false,
    ),
    (
      'may not use the microphone',
      (_, input) => input.permissionsGranted = false,
      false,
    ),
  ]) {
    test('a call that $what ${starts ? 'takes' : 'leaves'} the temporary chat '
        'it was agreed to for', () async {
      final input = _FakeVoiceInputService();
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
        ..httpClientAdapter = _Harbor()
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
      refuse(container, input);
      agreeToEarlierMessages(container, earlierMessagesNotSent(container)!);

      final result = await container
          .read(chatVoiceModeControllerProvider.notifier)
          .start(startNewConversation: false, admittedModel: _model);

      check(result == ChatVoiceModeStartResult.started).equals(starts);
      final open = container.read(activeConversationProvider)!;
      check(open.id == chatId).equals(!starts);
      check(open.messages.map((message) => message.content))
          .deepEquals(['Any herons?', 'Two.']);
      check(container.read(earlierMessagesYesProvider)).isNull();
      check(earlierMessagesNotSent(container) == null).equals(starts);
    });
  }
}
