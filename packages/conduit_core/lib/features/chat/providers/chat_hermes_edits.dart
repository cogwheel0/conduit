part of 'chat_providers.dart';

/// The [question] of a Hermes chat as it is kept, about to be sent again: [kept] if
/// that is an edit. One goes out from here, to the place that [rewind] cuts.
SentMessage? _editGoesOut(
  dynamic ref,
  SentMessage? kept,
  ChatMessage? question,
  ({String sessionId, int? rowId, int? lastRowId, bool promptStored})? rewind,
) {
  final sent =
      kept ?? (ref.read(sentMessagesProvider) as SentMessages).of(question?.id);
  if (question != null && (kept != null || (sent?.isEdit ?? false))) {
    sent!.goesOut(
      question.id,
      rewind == null
          ? null
          : EditPlace.inside(row: rewind.rowId, seen: rewind.lastRowId),
    );
  }
  return sent;
}

/// [kept] goes into [session], made for it on the connection in use, behind what of
/// [seeded] is put there first.
Future<void> _editGoesInto(
  dynamic ref,
  SentMessage? kept,
  String session,
  HermesReplay? seeded,
) async {
  final seeds = _hermesHistoryAsText(seeded?.history ?? const []);
  kept?.goesInto(
    EditPlace.into(
      session,
      behind: seeds.where((entry) => entry['role'] == 'user').length,
      on: ref.read(hermesDraftOwnerProvider) as String?,
    ),
  );
  await kept?.told;
}

/// Hermes didn't take a question that was asked again, edited or not: the chat is as
/// it was. [error] is what it, or the way to it, said; null while it still ends the
/// answer before.
final class HermesTurnRefused implements Exception {
  const HermesTurnRefused([this.error]);

  final ChatMessageError? error;

  @override
  String toString() => 'The question was not sent. Try again.';
}

/// An edit that a Stop took back before Hermes could have it: there is nothing to
/// tell, but its editor has the words again.
final class HermesTurnStopped extends HermesTurnRefused {
  const HermesTurnStopped();
}

/// Holds what is sent to the queue of Hermes session [sessionId] behind a question of this
/// app, until what this gives is called ([HermesQuestionsAhead.questionAhead]).
void Function() _hermesQuestionAhead(dynamic ref, String? sessionId) =>
    switch (ref.read(hermesApiServiceProvider)) {
      final HermesDesktopApiService service when sessionId != null =>
        service.questionAhead(sessionId),
      _ => () {},
    };

/// How long Hermes may take to end an answer that an edit replaces.
const Duration _kHermesEndsAnswerWithin = Duration(seconds: 10);

/// What is kept of the run that writes answer [id] of [chat], or wrote it last.
_HermesRunProjection? _hermesRunOf(dynamic ref, Conversation chat, String id) =>
    (ref.read(_hermesRunProjectionStoreProvider) as _HermesRunProjectionStore)
        .forOwner(
          ownerConversationId: chatMutationOwnerScopeForConversation(chat),
          backendIdentity: null,
        )
        .where((run) => run.message.id == id)
        .firstOrNull;

/// The answers [ids] of [active] leave the chat for good: what their runs kept of
/// them is not joined to another row, or brought back.
void _forgetHermesAnswers(dynamic ref, Conversation active, List<String> ids) {
  final store =
      ref.read(_hermesRunProjectionStoreProvider) as _HermesRunProjectionStore;
  store
      .forOwner(
        ownerConversationId: chatMutationOwnerScopeForConversation(active),
        backendIdentity: null,
      )
      .where((answer) => ids.contains(answer.message.id))
      .forEach(store.discard);
}

/// Stops the answers of [active] that are being written after message [index], as
/// Stop does, and completes once Hermes is done with them: it takes no cut before,
/// and stores what was said until then. Null when none is.
Future<void>? _endHermesAnswers(dynamic ref, Conversation active, int index) {
  final running = [
    for (final message
        in (ref.read(chatMessagesProvider) as List<ChatMessage>).skip(
          index + 1,
        ))
      if (message.role == 'assistant' && message.isStreaming) message.id,
  ];
  if (running.isEmpty) return null;
  final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
  final service = ref.read(hermesApiServiceProvider) as HermesBackendService?;
  final session = active.metadata['hermesSessionId'];
  final stops = [
    for (final id in running)
      ?registry.cancel(
        hermesRunKeyForConversation(
          ref,
          conversation: active,
          assistantMessageId: id,
        ),
      ),
  ];
  _forgetHermesAnswers(ref, active, running);
  Future<void> ends() async {
    await Future.wait([
      for (final stop in stops) stop.then((_) {}, onError: (Object _) {}),
    ]);
    if (service is! HermesDesktopApiService || session is! String) return;
    // One that another app asked for.
    if (stops.isEmpty) await service.interrupt(session);
    await service
        .turnStatesFor(session)
        .firstWhere((state) => state != HermesDesktopTurnState.running);
  }

  return ends().timeout(
    _kHermesEndsAnswerWithin,
    onTimeout: () => throw const HermesTurnRefused(),
  );
}

/// The open chat is [active] again, in its own session, with [messages]: Hermes took
/// nothing into the one made for an edit, [from]'s, which goes.
void _backToHermesSession(
  dynamic ref,
  Conversation active, {
  required Conversation from,
  required List<ChatMessage> messages,
}) {
  final made = validateHermesOpaqueIdentifier(from.metadata['hermesSessionId']);
  final own = validateHermesOpaqueIdentifier(
    active.metadata['hermesSessionId'],
  );
  ref
      .read(activeConversationInPlaceRemapProvider.notifier)
      .mark(
        fromId: from.id,
        toId: active.id,
        namespace: ActiveConversationRemapNamespace.hermes,
      );
  ref.read(hermesActiveSessionProvider.notifier).set(own);
  ref
      .read(activeConversationProvider.notifier)
      .set(
        inheritNativeHermesConversationProvenance(
          active,
          active.copyWith(messages: messages),
        ),
      );
  final service = ref.read(hermesApiServiceProvider) as HermesBackendService?;
  if (service != null && made != null && made != own) {
    _deleteLateHermesSessionBestEffort(
      service,
      made,
      deadline: _hermesLateSessionCleanupDeadline,
    );
    if (from.metadata[kHermesConnectionIdentityMetadataKey]
        case final String connection) {
      _forgetTurnsBefore(ref, connection, made);
    }
    ref.invalidate(hermesSessionsProvider);
  }
}

/// A REST copy's earlier messages live only on this device (see
/// [HermesCopiedHistoryStore]). When the copy moves to another session (a
/// new Responses chain's, or one Hermes moved its chain to), they follow it
/// with the turns the copy stored: Hermes gives the new session neither, so
/// reopening it would drop them. When those turns are over the bound a copy
/// may keep, the earlier messages alone follow. Throws when none can be kept
/// for the new session.
///
/// With [before] the new session goes on from there, in any chat: what follows
/// that in [fromSessionId], or can't be read there, stays behind.
Future<void> _carryHermesCopiedHistory(
  dynamic ref,
  HermesApiService service, {
  required String connectionIdentity,
  required String? fromSessionId,
  required String toSessionId,
  List<ChatMessage>? before,
  bool isAhead = false,
}) async {
  final store =
      ref.read(hermesCopiedHistoryStoreProvider) as HermesCopiedHistoryStore;
  final saved = fromSessionId == null
      ? null
      : await store.load(
          connectionIdentity: connectionIdentity,
          sessionId: fromSessionId,
        );
  if (saved == null && before == null) return;
  // The copy's own turns join them when they can be read; without them
  // the earlier messages still follow, rather than none.
  List<Map<String, dynamic>> own = const [];
  try {
    if (fromSessionId != null) {
      own = await service.getSessionMessages(fromSessionId);
    }
  } catch (error) {
    DebugLogger.warning(
      'copied-history-carry-read-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
  var merged = mergeHermesCopiedHistory(saved ?? const [], own);
  final cut = before == null
      ? null
      : hermesBranchCut(
          transcript: merged,
          messages: before,
          index: before.length - 1,
        );
  if (before != null) {
    merged = cut == null
        ? _hermesHistoryAsText(
            _hermesVisibleHistory(
              before,
              inputImagesSupported: false,
              maxMessages: HermesCopiedHistoryStore.maxCopyMessages,
            ).history,
          )
        : merged.sublist(0, cut.end);
  }
  final kept = await store.save(
    connectionIdentity: connectionIdentity,
    sessionId: toSessionId,
    messages: merged,
    isAhead: isAhead,
  );
  if (cut != null && fromSessionId != null) {
    // They keep their ids, and so the cards of their local documents.
    await HermesLocalDocumentTrustStore.rebindForkedSession(
      connectionIdentity: connectionIdentity,
      sourceSessionId: fromSessionId,
      targetSessionId: toSessionId,
      messageIdMap: {
        for (final row in kept)
          if (row['id'] case final Object id) '$id': '$id',
      },
    );
  }
  if (kept.isNotEmpty || merged.isEmpty) return;
  if (saved == null || before != null) return;
  // The newest of the copy's own messages alone is over the bound, so none
  // was kept: the earlier messages are, without the copy's own turns.
  DebugLogger.warning('copied-history-carry-trimmed', scope: 'hermes/sessions');
  final earlier = await store.save(
    connectionIdentity: connectionIdentity,
    sessionId: toSessionId,
    messages: saved,
  );
  if (earlier.isEmpty && saved.isNotEmpty) {
    throw StateError("Hermes could not keep this chat's earlier messages.");
  }
}

void _forgetTurnsBefore(dynamic ref, String connection, String session) {
  (ref.read(hermesCopiedHistoryStoreProvider) as HermesCopiedHistoryStore)
      .forgetSession(connectionIdentity: connection, sessionId: session)
      .ignore();
  HermesLocalDocumentTrustStore.forgetSession(
    connectionIdentity: connection,
    sessionId: session,
  ).ignore();
}

/// A question asked again over the API server goes into session [toSessionId], made
/// for it: Hermes takes no cut there, and stores nothing of what was said [before].
/// This device keeps that, as a copy's. What it can't keep is missing as the chat is
/// opened again, but the question goes out all the same.
///
/// [isAhead] of the question, which Hermes may still refuse, no other chat's turns go for
/// them: [HermesCopiedHistoryStore.dropOldest] does that once it has the question.
Future<void> _keepTurnsBefore(
  dynamic ref,
  HermesBackendService service,
  Conversation? chat, {
  required String? connectionIdentity,
  required String toSessionId,
  required List<ChatMessage> before,
  bool isAhead = false,
}) async {
  if (service is! HermesApiService ||
      connectionIdentity == null ||
      before.isEmpty ||
      !isNativeHermesConversation(chat)) {
    return;
  }
  try {
    await _carryHermesCopiedHistory(
      ref,
      service,
      connectionIdentity: connectionIdentity,
      fromSessionId: _leavesHermesConnection(ref, chat)
          ? null
          : validateHermesOpaqueIdentifier(chat!.metadata['hermesSessionId']),
      toSessionId: toSessionId,
      before: before,
      isAhead: isAhead,
    );
  } catch (error) {
    DebugLogger.warning(
      'turns-before-not-kept',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// The page has [rows] again, which it had before. In a Hermes chat they are just as
/// they were, and the open chat has them, too: nothing kept of their answers is joined
/// to them a second time.
void showRowsAgain(dynamic ref, List<ChatMessage> rows) {
  if (isNativeHermesConversation(
    ref.read(activeConversationProvider) as Conversation?,
  )) {
    _putHermesRowsBack(ref, rows);
    keepHermesChatAsShown(ref);
    return;
  }
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier).setMessages(
    rows,
  );
}

void _putHermesRowsBack(dynamic ref, List<ChatMessage> rows) {
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier.shownIds.reread(notifier._messages, rows);
  notifier
    .._messages = List<ChatMessage>.unmodifiable(rows)
    .._syncStreamingProfileWithState();
}

/// The open Hermes chat has the messages that the page shows: a run binds its session
/// to the chat with those of that moment, and they can be taken back since.
void keepHermesChatAsShown(dynamic ref) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final page = ref.read(chatMessagesProvider) as List<ChatMessage>;
  if (!isNativeHermesConversation(chat) || listEquals(chat!.messages, page)) {
    return;
  }
  ref
      .read(activeConversationProvider.notifier)
      .set(
        inheritNativeHermesConversationProvenance(
          chat,
          chat.copyWith(messages: page),
        ),
      );
}

/// Replays an edited user turn in a Hermes session while retaining Conduit's
/// persisted local image/document descriptors. Reopened local documents no
/// longer have a source filesystem attachment, so sending their old opaque id
/// through the normal composer pipeline would either fail or silently drop the
/// reference text.
///
/// An answer that is still being written is stopped first. The question and its
/// new answer's place are shown at once, before Hermes is done with that one and
/// asked where to cut. What was there is back where Hermes says no before its session
/// is another one: once that was cut, or can have the prompt ([onTaken]), the edited
/// question stays. A Stop until then brings it back, too ([HermesTurnStopped]).
Future<void> regenerateEditedHermesUserMessage(
  dynamic ref, {
  required String messageId,
  required String content,
  void Function()? requireWanted,
  HermesHistoryQuestion? question,
  SentMessage? kept,
  void Function(String answer)? onShown,
  void Function()? onTaken,
}) async {
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (!isNativeHermesConversation(active)) {
    throw StateError('The active conversation is not a Hermes session.');
  }
  final index = (ref.read(chatMessagesProvider) as List<ChatMessage>)
      .indexWhere(
        (message) => message.id == messageId && message.role == 'user',
      );
  if (index < 0) throw StateError('The Hermes user message was not found.');
  final ended = _endHermesAnswers(ref, active!, index);
  // With what was said until the stop.
  final messages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );

  final original = messages[index];
  // A prompt kept off a model switch has no stored text: the edit drops the
  // note that says so, and the cut falls after the turns before it.
  final neverSent = hermesUserTurnNeverSent(messages, index);
  // The text the session stores for this turn, kept until it is replaced:
  // a retry after a replacement that failed before its cut finds the turn
  // by it.
  final storedContent = switch (original.metadata?[
    kHermesStoredUserContentKey
  ]) {
    final String stored => stored,
    _ => original.content,
  };
  final now = clock.now();
  final edited = original.copyWith(
    content: content,
    // Hermes stores it as a new message: the time line is above it, not above
    // its answer.
    timestamp: now,
    timeUnknown: false,
    // The text Hermes stored for the prompt as read is the old prompt's: a
    // replayed history gives the model the edited words. The row it was
    // read from stays, and is where the edit cuts.
    metadata: <String, dynamic>{
      ...?original.metadata,
      'childrenIds': const <String>[],
      if (!neverSent) kHermesStoredUserContentKey: storedContent,
    }..remove(kHermesStoredPromptMeta),
  );
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  notifier.setMessages([...messages.sublist(0, index), edited]);
  final answer = ChatMessage(
    id: const Uuid().v4(),
    role: 'assistant',
    content: '',
    timestamp: now,
    model: (ref.read(selectedModelProvider) as Model?)?.id,
    isStreaming: true,
    metadata: const {'transport': kHermesTransport},
  );
  notifier.addMessage(answer);
  onShown?.call(answer.id);
  await _askHermesAgain(
    ref,
    active,
    answer: answer,
    replaces: null,
    before: messages,
    index: index,
    ended: ended,
    kept: kept,
    onTaken: onTaken,
    ask: (shown) => regenerateMessage(
      ref,
      content,
      null,
      // A Desktop session finds the turn to cut by the text it stored: the
      // one before any edit, or the one shown now once an edit went through.
      hermesOriginalUserContent: neverSent ? null : storedContent,
      hermesPreviousUserContent: neverSent ? null : original.content,
      hermesPromptNeverSent: neverSent,
      hermesQuestion: question,
      hermesKept: kept,
      requireWanted: requireWanted,
      hermesShown: shown,
    ),
  );
  await forgetReplacedHermesStoredContent(ref, messageId: messageId);
}

/// The versions of the answer in place of [replaced]. Hermes's gateway keeps no answer
/// that was replaced, and the chat is read again from it as the new one ends: a version
/// kept here would be gone again a moment later. The API server's chat is not read again
/// while it is open.
List<ChatMessageVersion> _versionsAskedAgain(
  dynamic ref,
  ChatMessage? replaced,
) =>
    replaced == null ||
        ref.read(hermesApiServiceProvider) is HermesDesktopTurnService
    ? const []
    : _buildReplayVersions(replaced);

/// Answers the last question of [active] again: its new answer's place is shown at
/// once, before Hermes is asked where to cut.
/// That is back, as it was, where Hermes doesn't take the question or a Stop comes
/// before it could.
Future<void> _regenerateShownHermesAnswer(
  dynamic ref,
  Conversation active, {
  required Model? model,
  required Future<void> Function(HermesShownAnswer shown) ask,
  void Function()? onTaken,
}) async {
  final notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  final before = List<ChatMessage>.of(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
  );
  final index = before.lastIndexWhere((message) => message.role == 'user');
  final last = before.lastOrNull;
  final replaces = last?.role == 'assistant' ? last : null;
  final now = clock.now();
  final answer = ChatMessage(
    id: replaces?.id ?? const Uuid().v4(),
    role: 'assistant',
    content: '',
    timestamp: now,
    model: model?.id,
    isStreaming: true,
    versions: _versionsAskedAgain(ref, replaces),
    metadata: {'modelName': ?model?.name, 'transport': kHermesTransport},
  );
  if (!questionGoesAgain(before[index], answer: replaces)) {
    const refusal = HermesAttachmentsUnsupportedException(
      FileRefusal(FileRefusalReason.notRegenerated),
    );
    // An answer that is there stays.
    if (replaces == null) {
      notifier.addMessage(
        answer.copyWith(
          isStreaming: false,
          error: chatMessageErrorFor(refusal),
        ),
      );
    }
    throw refusal;
  }
  // Hermes stores the question anew: the time line is above it, not above its
  // answer.
  notifier.updateMessageById(
    before[index].id,
    (question) => question.copyWith(timestamp: now, timeUnknown: false),
  );
  if (replaces == null) {
    notifier.addMessage(answer);
  } else {
    // Its versions may not tell it from the old one.
    ref.read(finishedAnswerReadersProvider).answerAskedAgain(answer.id);
    notifier.updateLastMessageWithFunction((_) => answer);
  }
  await _askHermesAgain(
    ref,
    active,
    answer: answer,
    replaces: replaces,
    before: before,
    index: index,
    ask: ask,
    onTaken: onTaken,
  );
}

/// Whether the session of [chat] was cut at [place], or has a question since: what it
/// holds tells, where the answer to a question that went there was lost. Null where it
/// can't be read: [isAway] if that is only as Hermes is out of reach.
Future<({bool? has, bool isAway})> _hermesHistoryHas(
  Object? service,
  Conversation chat,
  EditPlace place,
) async {
  final session = chat.metadata['hermesSessionId'];
  if (service is! HermesDesktopApiService || session is! String) {
    return (has: null, isAway: false);
  }
  final List<Map<String, dynamic>> rows;
  try {
    rows = await service.storedMessages(session);
  } catch (error) {
    return (has: null, isAway: hermesOutOfReach(error));
  }
  final ids = rows.map(hermesTranscriptRowId).nonNulls;
  final row = place.row;
  return (
    has: row == null
        ? ids.any((id) => id > (place.seen ?? 0))
        : !ids.contains(row),
    isAway: false,
  );
}

/// [_hermesHistoryHas] once Hermes is back, for answer [answerId] of [chat], which
/// stands there failed until then. If Hermes never got its question, the chat is read
/// again without it, and the words of an edit, [kept], are in the message box.
///
/// That is over as [service] closes, with the next question asked in the chat, and where
/// its history can't be read for another reason. The words stay kept then: they are
/// settled as the chat is opened.
void _settleOnceRead(
  ProviderContainer container,
  HermesDesktopApiService service,
  Conversation chat,
  EditPlace place, {
  required String answerId,
  required SentMessage? kept,
  required bool Function() isNewest,
}) {
  final session = chat.metadata['hermesSessionId'] as String;
  final reach = HermesReachWait(lifecycle: container.read(appLifecycleProvider));
  late final StreamSubscription<String> changes;
  final over = Completer<void>();
  var looks = false;
  Future<void> look() async {
    if (looks) return;
    looks = true;
    bool stands() => !over.isCompleted && isNewest();
    var (:has, :isAway) = await _hermesHistoryHas(service, chat, place);
    while (isAway &&
        stands() &&
        await reach.again(until: over.future) &&
        stands()) {
      (:has, :isAway) = await _hermesHistoryHas(service, chat, place);
    }
    looks = false;
    reach.close();
    // Back, and gone again for long: the next change looks once more.
    if (isAway && stands()) return;
    unawaited(changes.cancel());
    if (has == null || !stands()) return;
    try {
      if (has) {
        kept?.isOpen = false;
        return;
      }
      _forgetHermesAnswers(container, chat, [answerId]);
      kept?.neverTaken().ignore();
      service.refreshTranscript(session);
    } on StateError {
      // The app or its window closes.
    }
  }

  changes = service.transcriptChanges
      .where((changed) => changed == session)
      .listen((_) => unawaited(look()), onDone: over.complete);
  service.readAgainOnceBack(session);
}

/// Has [ask] ask question [index] of [before], the messages of [active], again. Its
/// [answer] is on the page already, in place of [replaces]. Until Hermes can have the
/// question, what goes wrong brings [before] back, and a Stop does.
Future<void> _askHermesAgain(
  dynamic ref,
  Conversation active, {
  required ChatMessage answer,
  required ChatMessage? replaces,
  required List<ChatMessage> before,
  required int index,
  required Future<void> Function(HermesShownAnswer shown) ask,
  Future<void>? ended,
  SentMessage? kept,
  void Function()? onTaken,
}) async {
  final asked = _hermesQuestionAhead(
    ref,
    active.metadata['hermesSessionId']?.toString(),
  );
  final service = ref.read(hermesApiServiceProvider);
  final config =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  final admission = config.captureSessionActionAdmission();
  // The connection was changed, or another chosen: that ends it, not Hermes.
  bool isSwitched() =>
      !identical(ref.read(hermesApiServiceProvider), service) ||
      admission != null && !config.sessionActionAdmissionIsCurrent(admission);
  final activeConversationId = conversationScopedId(active);
  final store =
      ref.read(_hermesRunProjectionStoreProvider) as _HermesRunProjectionStore;
  final chat = chatMutationOwnerScopeForConversation(active);
  final asks = store.asks(chat);
  var goesOut = false;
  var hasIt = false;
  // Whether only the session's history can say that it has it.
  var isOpen = false;
  EditPlace? cut;
  var isWanted = true;
  /// The answer, while its chat is open and nothing came after it.
  ChatMessage? shown() {
    final current = ref.read(activeConversationProvider) as Conversation?;
    // An edit can go to a session made for it, whose chat this one is then.
    if (current == null ||
        !conversationMatchesScopedId(current, activeConversationId) &&
            !isActiveConversationInPlaceRemap(ref, active.id, current.id)) {
      return null;
    }
    final last = (ref.read(chatMessagesProvider) as List<ChatMessage>)
        .lastOrNull;
    return last?.id == answer.id ? last : null;
  }

  bool waits() => shown()?.isStreaming ?? false;

  void takeBack() {
    final current = ref.read(activeConversationProvider) as Conversation;
    _forgetHermesAnswers(ref, current, [answer.id]);
    final page = ref.read(chatMessagesProvider) as List<ChatMessage>;
    final restored = [
      // One changed since is newer than what was cut.
      ...page.takeWhile((message) => message.id != before[index].id),
      ...before.sublist(index),
    ];
    if (current.id != active.id) {
      _backToHermesSession(ref, active, from: current, messages: restored);
    }
    _putHermesRowsBack(ref, restored);
    // The old answer is no new one to read aloud. By its own versions, so once it is back.
    ref.read(finishedAnswerReadersProvider).answersStopped({answer.id});
    // A regenerate shows its old answer again itself first.
    if (replaces == null) keepHermesChatAsShown(ref);
  }

  // Hermes can take long to end an answer, or to tell its history. A Stop doesn't wait
  // for that.
  final stopped = Completer<void>();
  final watch = _shownIn(ref).listen(chatMessagesProvider, (_, _) {
    final left = shown();
    if (goesOut || stopped.isCompleted || left == null) return;
    if (!left.isStreaming && left.error == null) stopped.complete();
  });

  try {
    if (ended != null) {
      Object? refusal;
      try {
        await Future.any([ended, stopped.future]);
        if (!identical(ref.read(hermesApiServiceProvider), service)) {
          refusal = const HermesTurnRefused();
        }
      } catch (error) {
        refusal = error;
      }
      // Another chat is open: nothing is left to refuse.
      if (shown() == null) return;
      if (refusal != null && !stopped.isCompleted) {
        // Found by its question where it is saved again, or given up.
        kept?.goesOut(before[index].id, null);
        throw refusal;
      }
    }
    final asking = stopped.isCompleted ? null : ask(
      (
        answer: answer.id,
        since: answer.timestamp,
        replaces: replaces,
        goesOut: (place) {
          goesOut = true;
          cut = place;
        },
        taken: ({bool sure = true}) {
          if (hasIt) return;
          isOpen = !sure && cut != null;
          hasIt = !isOpen;
          if (!hasIt) return;
          asked();
          onTaken?.call();
        },
        isWanted: () => isWanted,
      ),
    );
    await Future.any([?asking, stopped.future]);
    // What it still comes to is nobody's: it can be asked again by now.
    if (stopped.isCompleted && !goesOut) {
      isWanted = false;
      asking?.ignore();
    }
    final run = goesOut && !hasIt
        ? _hermesRunOf(ref, active, answer.id)
        : null;
    if (isOpen && (shown() ?? run?.message)?.error != null) {
      // Its own run is counted once more.
      bool isNewest() => store.asksIn(chat) == asks + 1;
      kept?.isOpen = true;
      final (:has, isAway: _) = await _hermesHistoryHas(service, active, cut!);
      if (isNewest()) kept?.isOpen = has == null;
      if (has == false && isNewest()) {
        // The chat was left: it is opened without the failed answer.
        if (shown() == null) {
          _forgetHermesAnswers(ref, active, [answer.id]);
          kept?.neverTaken().ignore();
        }
        throw HermesTurnRefused(
          answerErrorFor(AnswerErrorCode.unreachable, _hermesSource(ref)),
        );
      }
      if (has == null && isNewest() && service is HermesDesktopApiService) {
        _settleOnceRead(
          _shownIn(ref),
          service,
          active,
          cut!,
          answerId: answer.id,
          kept: kept,
          isNewest: isNewest,
        );
      }
    }
    if (isOpen) {
      hasIt = true;
      onTaken?.call();
    }
    // An edit's words have to go back to its editor.
    if (!goesOut && replaces != null && isSwitched()) {
      if (shown() != null) takeBack();
      return;
    }
    if (!goesOut && waits()) {
      throw StateError('The question was not sent. Try again.');
    }
    if (hasIt) return;
    final left = shown();
    if (left?.error case final error?) throw HermesTurnRefused(error);
    if (left == null || left.isStreaming) return;
    // A model switch that was declined, or a command that Hermes answered here,
    // leaves its note.
    final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
    if (!goesOut || run != null && registry.wasStopped(run.cancelToken)) {
      takeBack();
      if (replaces != null) return;
      if (!goesOut) kept?.goesOut(before[index].id, null);
      throw const HermesTurnStopped();
    }
  } catch (_) {
    // Asking again is a branch operation, but the original branch must remain
    // intact when the replacement cannot even be started.
    if (!hasIt && (waits() || shown()?.error != null)) takeBack();
    if (!hasIt && replaces != null && isSwitched()) return;
    rethrow;
  } finally {
    watch.close();
    asked();
  }
}

/// Drops the text a Desktop turn was stored with before an edit
/// ([kHermesStoredUserContentKey]) once the session stores the edited text:
/// from then on it names nothing of this turn, and another app may send the
/// same text as a later one, which an edit would then cut instead. Kept when
/// the session still holds the old text at the turn's place (even if a later
/// turn holds the edited one) or cannot be read.
@visibleForTesting
Future<void> forgetReplacedHermesStoredContent(
  dynamic ref, {
  required String messageId,
}) async {
  final service = ref.read(hermesApiServiceProvider);
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (service is! HermesDesktopTurnService ||
      !isNativeHermesConversation(active)) {
    return;
  }
  final sessionId = validateHermesOpaqueIdentifier(
    active!.metadata['hermesSessionId'],
  );
  if (sessionId == null) return;
  final List<Map<String, dynamic>> transcript;
  try {
    transcript = await service.getCurrentSessionMessages(sessionId);
  } catch (_) {
    return;
  }
  final current = ref.read(activeConversationProvider) as Conversation?;
  if (current == null || !isSameStoredConversation(current, active)) return;
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final index = messages.indexWhere(
    (message) => message.id == messageId && message.role == 'user',
  );
  if (index < 0 ||
      messages[index].metadata?[kHermesStoredUserContentKey] == null ||
      hermesTranscriptUserRowIndex(
            transcript: transcript,
            // What the message shows now decides, not the row it was read
            // from, which may still hold the text before the edit.
            messages: [
              for (final (place, message) in messages.indexed)
                place == index
                    ? message.copyWith(
                        metadata: {...?message.metadata}
                          ..remove(kHermesRowIdMeta),
                      )
                    : message,
            ],
            index: index,
            // The edited text is stored at the turn's own place. Out of
            // place, the same text is a turn another app sent.
            inPlaceOnly: true,
          ) ==
          null) {
    return;
  }
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
      .updateMessageById(messageId, (message) {
        final metadata = Map<String, dynamic>.from(message.metadata ?? const {})
          ..remove(kHermesStoredUserContentKey);
        return message.copyWith(metadata: metadata);
      });
}
