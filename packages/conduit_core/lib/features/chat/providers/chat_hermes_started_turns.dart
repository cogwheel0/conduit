part of 'chat_providers.dart';

/// The turn that Hermes runs already, which the run of this owner only follows.
final _followed = Expando<HermesStartedTurn>();

/// The answers being written, by id, of turns that are followed so, in every chat. A
/// host tells them as not its own: only a Stop ends one at Hermes.
final followedHermesAnswersProvider = Provider<Set<String>>((_) => {});

/// Lets go of [answerId] of [followedHermesAnswersProvider], as its chat closes: Hermes
/// goes on with it, and is told nothing.
void leaveFollowedHermesAnswer(ProviderContainer container, String answerId) {
  if (!container.read(followedHermesAnswersProvider).contains(answerId)) return;
  final registry = container.read(hermesRunRegistryProvider);
  container
      .read(_hermesRunProjectionStoreProvider)
      .leave({answerId})
      .forEach(registry.leave);
}

/// What [chat] hears of its Hermes: another one in use, and turns that begin there.
void _followHermes(Ref ref, ChatMessagesNotifier chat) {
  _followHermesStartedTurns(ref);
  ref.listen<HermesBackendService?>(hermesApiServiceProvider, (_, next) {
    // A cold recovery is authorized and routed by the concrete Hermes
    // service that started it. Retire that attempt on every owner change;
    // otherwise the old poll blocks the new service behind the same-message
    // guard and can leave the checkpoint streaming forever.
    chat._cancelColdHermesRecovery();
    if (next == null) return;
    final active = ref.read(activeConversationProvider);
    if (active != null) {
      unawaited(chat._recoverColdHermesCheckpointIfNeeded(active));
    }
  });
}

/// Has the open Hermes chat tell of a turn that began without a run here: one that
/// waited in its queue, or another device's. Its question and answer are in the
/// chat as if they were sent here, and the answer streams.
void _followHermesStartedTurns(Ref ref) {
  StreamSubscription<HermesStartedTurn>? turns;
  ref
    ..listen(hermesApiServiceProvider, (_, service) {
      turns?.cancel();
      turns = service is HermesDesktopApiService
          ? service.startedTurns.listen(
              (started) => _followHermesTurn(ref.container, service, started),
            )
          : null;
    }, fireImmediately: true)
    ..onDispose(() => turns?.cancel());
}

void _followHermesTurn(
  ProviderContainer ref,
  HermesDesktopApiService service,
  HermesStartedTurn started,
) {
  final chat = ref.read(activeConversationProvider);
  if (!isNativeHermesConversation(chat)) return;
  final storedId = chat!.metadata['hermesSessionId'];
  if (storedId is! String || !service.isSameChat(storedId, started.storedId)) {
    return;
  }
  final existing = ref.read(chatMessagesProvider);
  // The answer before it was under way as the chat was opened, and is read once it
  // is over: that shows this turn, too.
  if (isRestoredHermesDesktopRunningMessage(existing.lastOrNull)) return;

  final selected = ref.read(selectedModelProvider);
  final model = selected != null && isHermesModel(selected)
      ? selected
      : hermesSyntheticModel(name: service.config.name);
  final parentId = _resolveOpenWebUiParentIdForNewUserMessage(existing);
  final answerId = const Uuid().v4();
  final question = ChatMessage(
    id: const Uuid().v4(),
    role: 'user',
    content: started.turn.text,
    timestamp: DateTime.now(),
    model: model.id,
    metadata: {
      'parentId': parentId,
      'childrenIds': <String>[answerId],
      'models': <String>[model.id],
    },
  );
  final answer = ChatMessage(
    id: answerId,
    role: 'assistant',
    content: '',
    timestamp: DateTime.now(),
    model: model.id,
    isStreaming: true,
    metadata: {
      'parentId': question.id,
      'childrenIds': const <String>[],
      'transport': kHermesTransport,
      if (model.name.trim().isNotEmpty) 'modelName': model.name.trim(),
    },
  );
  final notifier = ref.read(chatMessagesProvider.notifier);
  if (parentId != null) {
    notifier.updateMessageById(
      parentId,
      (parent) => parent.copyWith(
        metadata: {
          ...?parent.metadata,
          'childrenIds': [
            ...message_tree.chatMessageChildrenIds(parent),
            question.id,
          ],
        },
      ),
    );
  }
  final followed = ref.read(followedHermesAnswersProvider)..add(answerId);
  notifier.addMessages([question, answer]);
  // It runs already: a watch that its run asks for only now can come after its end.
  // Then the push stays silent, and the app has to tell of it.
  _noteHermesRunStart(ref, service, storedId, usesOpenWebUiBackend: false);
  final owner = _HermesConversationOwner.capture(ref, chat);
  _followed[owner] = started;
  unawaited(
    _dispatchHermesRunFromChat(
      ref,
      assistantMessageId: answerId,
      assistantSeed: answer,
      input: question.content,
      existingMessages: existing,
      turnMessages: [...existing, question, answer],
      reasoningEffort: null,
      model: model,
      question: HermesHistoryQuestion(),
      capturedOwner: owner,
    ).catchError((Object error) {
      DebugLogger.warning(
        'started-turn-not-followed',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }).whenComplete(() => followed.remove(answerId)),
  );
}
