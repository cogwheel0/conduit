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

/// Replays an edited user turn in a Hermes session while retaining Conduit's
/// persisted local image/document descriptors. Reopened local documents no
/// longer have a source filesystem attachment, so sending their old opaque id
/// through the normal composer pipeline would either fail or silently drop the
/// reference text.
///
/// The question and its answer's place are shown at once, before Hermes is
/// asked where to cut. What was there is back if that fails; a Stop until then
/// ends the answer, and nothing is sent.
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
  final activeConversationId = conversationScopedId(active!);
  final messages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );
  final index = messages.indexWhere(
    (message) => message.id == messageId && message.role == 'user',
  );
  if (index < 0) throw StateError('The Hermes user message was not found.');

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
  final edited = original.copyWith(
    content: content,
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
    timestamp: DateTime.now(),
    model: (ref.read(selectedModelProvider) as Model?)?.id,
    isStreaming: true,
    metadata: const {'transport': kHermesTransport},
  );
  notifier.addMessage(answer);
  onShown?.call(answer.id);
  var goesOut = false;
  // Only while the answer waits here for its run: a chat opened since, or a
  // Stop, is left as it is.
  bool waitsHere() {
    if (goesOut) return false;
    final current = ref.read(activeConversationProvider) as Conversation?;
    if (current == null ||
        !conversationMatchesScopedId(current, activeConversationId)) {
      return false;
    }
    final last = (ref.read(chatMessagesProvider) as List<ChatMessage>)
        .lastOrNull;
    return last?.id == answer.id && last!.isStreaming;
  }

  try {
    await regenerateMessage(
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
      hermesShown: (
        answer: answer.id,
        since: answer.timestamp,
        goesOut: () => goesOut = true,
      ),
      onHermesTaken: onTaken,
    );
    if (waitsHere()) throw StateError('The edit was not sent. Try again.');
    await forgetReplacedHermesStoredContent(ref, messageId: messageId);
  } catch (_) {
    // Editing is a branch operation, but the original branch must remain
    // intact when the replacement cannot even be started.
    if (waitsHere()) {
      final page = ref.read(chatMessagesProvider) as List<ChatMessage>;
      notifier.setMessages([
        // One changed since is newer than what was cut.
        ...page.take(page.length - 2),
        ...messages.sublist(index),
      ]);
    }
    rethrow;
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
