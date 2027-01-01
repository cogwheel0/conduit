part of 'chat_providers.dart';

/// The turn that Hermes runs already, which the run of this owner only follows.
final _followed = Expando<HermesStartedTurn>();

/// Whether a run follows the turn.
final _isFollowed = Expando<bool>();

/// The answers being written, by id, of turns that are followed so, in every chat, and
/// whether each is to a message queued here. A host tells them as not its own: only a
/// Stop ends one at Hermes.
final followedHermesAnswersProvider = Provider<Map<String, bool>>((_) => {});

/// What stops each of [followedHermesAnswersProvider] at Hermes, and says whether it did.
final _followedHermesStopsProvider =
    Provider<Map<String, Future<bool> Function()>>((_) => {});

/// The turn of a message queued here that Hermes began last, in the chat open where this
/// is read. Each is its own event: no two are equal.
final class HermesTurnBegunHere {
  const HermesTurnBegunHere({required this.questionId, required this.answerId});

  final String questionId;
  final String answerId;
}

final hermesTurnBegunHereProvider =
    NotifierProvider<HermesTurnBegunHereNotifier, HermesTurnBegunHere?>(
      HermesTurnBegunHereNotifier.new,
    );

final class HermesTurnBegunHereNotifier extends Notifier<HermesTurnBegunHere?> {
  @override
  HermesTurnBegunHere? build() => null;

  void _begins(HermesTurnBegunHere turn) => state = turn;
}

/// The chat with the turn of [owner], as its session is bound to it: [messages], as the
/// turn was sent. A followed one takes them as they are by then: it isn't waited for,
/// and the next can have begun.
List<ChatMessage> _messagesOfTurn(
  dynamic ref,
  _HermesConversationOwner owner,
  List<ChatMessage> messages,
) => _followed[owner] == null || !owner.isActive(ref)
    ? messages
    : ref.read(chatMessagesProvider) as List<ChatMessage>;

/// Lets go of [answerId] of [followedHermesAnswersProvider], as its chat closes: Hermes
/// goes on with it, and is told nothing.
void leaveFollowedHermesAnswer(ProviderContainer container, String answerId) {
  if (!container.read(followedHermesAnswersProvider).containsKey(answerId)) return;
  final registry = container.read(hermesRunRegistryProvider);
  container
      .read(_hermesRunProjectionStoreProvider)
      .leave({answerId})
      .forEach(registry.leave);
}

/// Counts the Stops that Hermes refused, or never heard: the turn goes on, and whoever
/// shows it says so.
final hermesStopsRefusedProvider = NotifierProvider<HermesStopsRefused, int>(
  HermesStopsRefused.new,
);

final class HermesStopsRefused extends Notifier<int> {
  @override
  int build() => 0;

  void _add() => state++;
}

/// Stops the turn that the gateway's session of [chat] runs, where [answer] stands for
/// it, and says whether Hermes did. Null where it doesn't.
Future<bool>? _stopHermesSessionTurn(
  dynamic ref,
  Conversation? chat,
  ChatMessage answer,
) {
  final followed = ref.read(_followedHermesStopsProvider)[answer.id]
      as Future<bool> Function()?;
  if (followed != null) {
    return followed().then((stopped) => stopped || _isRefused(ref));
  }
  final session = chat?.metadata['hermesSessionId'];
  final service = ref.read(hermesApiServiceProvider) as HermesBackendService?;
  return isNativeHermesConversation(chat) &&
          isRestoredHermesDesktopRunningMessage(answer) &&
          session is String &&
          service is HermesSessionTurns
      ? (service as HermesSessionTurns)
            .interrupt(session)
            .then(
              (_) => true,
              onError: (Object error) {
                DebugLogger.warning(
                  'session-turn-not-stopped',
                  scope: 'hermes/cancel',
                  data: {'errorType': error.runtimeType.toString()},
                );
                return _isRefused(ref);
              },
            )
      : null;
}

/// Counts a Stop that was refused; false. With its chat closed, nobody is left to tell.
bool _isRefused(dynamic ref) {
  if (ref.mounted as bool) {
    (ref.read(hermesStopsRefusedProvider.notifier) as HermesStopsRefused)._add();
  }
  return false;
}

/// What [chat] hears of its Hermes: another one in use, and turns that begin there.
void _followHermes(Ref ref, ChatMessagesNotifier chat) {
  _followHermesStartedTurns(ref, closedChats: chat.followsOthers);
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
///
/// One to a message queued here is followed also while its chat isn't open, as what is
/// sent is: it can wait for an approval. Its chat has it as it is opened again. That is
/// for the app's own page ([closedChats]), not for that of one chat in a host.
void _followHermesStartedTurns(Ref ref, {required bool closedChats}) {
  StreamSubscription<HermesStartedTurn>? turns;
  ref
    ..listen(hermesApiServiceProvider, (_, service) {
      turns?.cancel();
      turns = service is HermesDesktopApiService
          ? service.startedTurns.listen(
              (started) {
                final container = ref.container;
                if (_followHermesTurn(container, service, started) ||
                    !closedChats ||
                    !started.queuedHere) {
                  return;
                }
                // Each page hears of it, and the one that shows its chat goes first.
                Timer.run(() {
                  if (_isFollowed[started] != true &&
                      ref.mounted &&
                      identical(ref.read(hermesApiServiceProvider), service)) {
                    _followHermesTurn(container, service, started, away: true);
                  }
                });
              },
            )
          : null;
    }, fireImmediately: true)
    ..onDispose(() => turns?.cancel());
}

/// Follows [started] where its chat is open, and says whether it is. With [away], where
/// it isn't: nothing is shown of it then.
bool _followHermesTurn(
  ProviderContainer ref,
  HermesDesktopApiService service,
  HermesStartedTurn started, {
  bool away = false,
}) {
  final active = ref.read(activeConversationProvider);
  final open = active?.metadata['hermesSessionId'];
  final isOpen =
      isNativeHermesConversation(active) &&
      open is String &&
      service.isSameChat(open, started.storedId);
  if (!isOpen && !away) return false;
  final storedId = isOpen ? open : started.storedId;
  final chat = isOpen ? active! : _closedHermesChat(ref, service, storedId);
  var existing = isOpen
      ? ref.read(chatMessagesProvider)
      : const <ChatMessage>[];
  final notifier = ref.read(chatMessagesProvider.notifier);
  // The turn before it ran as the chat was opened, and no run here wrote its answer.
  final unwritten = isRestoredHermesDesktopRunningMessage(existing.lastOrNull);
  if (unwritten) {
    // A host that follows it reads the chat for this one, too.
    if (isHermesRunningAnswer(existing.last)) return true;
    existing = notifier._messages = hermesMessagesThrough(
      hermesMessagesOnceOver(existing),
      started.before,
    );
  }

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
  final followed = ref.read(followedHermesAnswersProvider)
    ..[answerId] = started.queuedHere;
  if (!started.queuedHere) notifier.answersAskedHere.follow(answerId);
  if (isOpen) notifier.addMessages([question, answer]);
  if (isOpen && started.queuedHere) {
    ref
        .read(hermesTurnBegunHereProvider.notifier)
        ._begins(
          HermesTurnBegunHere(questionId: question.id, answerId: answerId),
        );
  }
  if (unwritten) {
    unawaited(
      _readAnswerBefore(ref, service, storedId, question.id, started.before),
    );
  }
  // It runs already: a watch that its run asks for only now can come after its end.
  // Then the push stays silent, and the app has to tell of it.
  _noteHermesRunStart(ref, service, storedId, usesOpenWebUiBackend: false);
  final owner = _HermesConversationOwner.capture(ref, chat);
  _followed[owner] = started;
  _isFollowed[started] = true;
  final cancelToken = CancelToken();
  // Already running at Hermes, so also before this device follows it. It can be another
  // device's: nothing but a Stop ends it there.
  var isStopped = false;
  final stops = ref.read(_followedHermesStopsProvider)
    ..[answerId] = () async => isStopped = await service.stopTurn(started);
  unawaited(
    cancelToken.whenCancel.then((ended) async {
      if (ended.error == kHermesTurnStopped && !isStopped) {
        await service.stopTurn(started);
      }
    }),
  );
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
      preRegisteredCancelToken: cancelToken,
    ).catchError((Object error) {
      DebugLogger.warning(
        'started-turn-not-followed',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }).whenComplete(() {
      followed.remove(answerId);
      stops.remove(answerId);
    }),
  );
  return true;
}

/// The chat of session [storedId], as opening it makes it.
Conversation _closedHermesChat(
  ProviderContainer ref,
  HermesDesktopApiService service,
  String storedId,
) => markNativeHermesConversation(
  Conversation(
    id: '$kHermesSessionConversationIdPrefix$storedId',
    title: hermesKnownSessionTitles(service)[storedId] ?? '',
    createdAt: DateTime.now(),
    updatedAt: DateTime.now(),
    metadata: {
      'backend': 'hermes',
      'hermesSessionId': storedId,
      kHermesConnectionIdentityMetadataKey: ?hermesConnectionIdentityInUse(ref),
    },
  ),
);

/// Puts the answer before question [questionId] there as Hermes has stored it: it was
/// written while no run here told of it. Where it can't be read, the words so far stay.
Future<void> _readAnswerBefore(
  ProviderContainer ref,
  HermesDesktopApiService service,
  String storedId,
  String questionId,
  HermesTurnRows? turn,
) async {
  try {
    final from =
        turn?.asked ??
        hermesLastQuestionRow(
          ref
              .read(chatMessagesProvider)
              .takeWhile((message) => message.id != questionId),
        );
    if (from == null) return;
    final rows = await _hermesRowsFrom(service, storedId, from);
    final messages = ref.read(chatMessagesProvider);
    final asked = messages.indexWhere((message) => message.id == questionId);
    if (asked < 0 || !identical(ref.read(hermesApiServiceProvider), service)) {
      return;
    }
    final before = messages.sublist(0, asked);
    final stored = hermesMessagesToChatMessages(
      rows,
      modelId: messages[asked].model ?? kHermesDefaultModelId,
      sensitiveValues: hermesSentSecrets(service),
    );
    ref.read(chatMessagesProvider.notifier)._messages = [
      ...withHermesAnswerRead(
        before,
        stored,
        question: messages[asked],
        turn: turn,
      ),
      ...messages.skip(asked),
    ];
  } catch (error) {
    DebugLogger.warning(
      'answer-before-not-read',
      scope: 'hermes/transport',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// The rows of session [storedId] from row [from] on, and some before it. A page can be
/// shorter than one answer with its steps, and begins at its first question.
Future<List<Map<String, dynamic>>> _hermesRowsFrom(
  HermesDesktopApiService service,
  String storedId,
  int from,
) async {
  var page = await service.getSessionMessagesPage(storedId);
  var rows = page.messages;
  bool isThere() => rows.any((row) => hermesTranscriptRowId(row) == from);
  while (!isThere() && page.hasOlder) {
    page = await service.getSessionMessagesPage(
      storedId,
      offset: page.nextOffset ?? 0,
      cursor: page.nextCursor,
      before: page.nextCursor == null ? hermesOldestRowId(rows) : null,
    );
    final joined = prependHermesOlderTranscriptPage(rows, page);
    if (joined.reset || joined.keptOlder.isEmpty) break;
    rows = joined.raw;
  }
  if (!isThere()) throw StateError('The question is not in the transcript.');
  return rows;
}
