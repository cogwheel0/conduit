part of 'chat_draft_queue.dart';

/// Whether what waits in the open chat is there again after the app was ended.
/// Not in a temporary or another person's chat, nor in one that a page shows in a
/// scope of its own, beside the app's.
final queueIsKeptProvider = Provider<bool>(_isKept);

bool _isKept(Ref ref) {
  final place = ref.watch(composerDraftContextProvider);
  return !place.temporary && place.store != null;
}

/// Whether one that waits in the open chat could not be stored, as far as is
/// known: another try of it can be on its way.
final queueLacksOneProvider = NotifierProvider<QueueLacksOne, bool>(
  QueueLacksOne.new,
);

class QueueLacksOne extends Notifier<bool> {
  @override
  bool build() => false;

  void _set(bool lacks) => state = lacks;
}

/// Whether a message waits to be sent in the conversation on screen: here, or
/// at the Desktop Gateway of a Hermes chat.
final activeChatHasWaitingMessageProvider = Provider.autoDispose<bool>(
  _activeChatHasWaitingMessage,
);

bool _activeChatHasWaitingMessage(Ref ref) {
  final drafts = ref.watch(activeChatDraftQueueProvider)?.drafts;
  if (drafts != null && drafts.isNotEmpty) return true;
  final atGateway = ref.watch(hermesOpenChatQueueIdProvider);
  return atGateway != null &&
      (ref.watch(hermesChatQueueProvider(atGateway))?.isNotEmpty ?? false);
}

/// The queue's share of a chat scope (see `chatSessionScopeOverrides`): the
/// queue itself and everything derived from the scope's chat, made again in
/// the scope so they follow its conversation and answer, not the root's.
List<Override> chatSessionScopedDraftQueueOverrides() => <Override>[
  chatMainAnswerActiveProvider.overrideWith(_chatMainAnswerActive),
  chatDraftQueueOfferProvider.overrideWith(_chatDraftQueueOffer),
  activeChatDraftQueueProvider.overrideWith(_activeChatDraftQueue),
  hermesOpenChatQueueIdProvider.overrideWith(hermesOpenChatQueueId),
  activeChatHasWaitingMessageProvider.overrideWith(
    _activeChatHasWaitingMessage,
  ),
  chatsAwaitingCopyProvider.overrideWith(ChatsAwaitingCopy.new),
  queueAwaitsCopyProvider.overrideWith(_queueAwaitsCopy),
  chatDraftQueueProvider.overrideWith(ChatDraftQueueController.new),
  queueLacksOneProvider.overrideWith(QueueLacksOne.new),
  queueOutlivesAccountProvider.overrideWithValue(false),
  composerDraftContextProvider.overrideWith(openChatDraftContext),
  queueIsKeptProvider.overrideWith(
    (ref) => ref.watch(windowsKeepDraftsProvider) && _isKept(ref),
  ),
  chatDraftQueueAdmissionWaitProvider.overrideWith(_turnGateAdmissionWait),
  chatTurnHoldsProvider.overrideWith(ChatTurnHolds.new),
];

/// How a host whose windows keep their drafts stores the files of a message that
/// waits in a [ChatDraftQueueChat] chat, as they are now. When it can say more of
/// them, this changes.
final waitingFilesProvider =
    Provider<
      List<String> Function(ChatDraftQueueChat kind, List<FileUploadState>)
    >(
      (_) =>
          (_, _) => const [],
    );

/// A waiting message on the disk, and what it was as that was written.
final class _KeptDraft {
  _KeptDraft(this.message, this.place);

  final WaitingMessage message;
  final double place;
  List<Object?> was = const [];

  /// It is on its way: from there on that says what becomes of it.
  bool out = false;

  bool isStill(List<Object?> now) =>
      now.length == was.length &&
      now.indexed.every((part) => part.$2 == was[part.$1]);
}

/// Keeps what waits on the disk, by what the queues are now: whatever changed
/// them, nobody has to say so.
mixin _QueuesKept on Notifier<List<ChatDraftQueue>> {
  /// By the draft's id.
  final Map<String, _KeptDraft> _kept = {};

  /// By their queue, the batches that are being sent.
  final Map<String, SentMessage> _batches = {};
  bool _keepDue = false;

  /// The highest place given in this run, and by queue the one its messages are
  /// behind: the highest before the first of them, or of a batch that left since.
  /// Such a batch keeps its places when it failed.
  double _last = 0;
  final Map<String, double> _under = {};

  ChatDraftQueue? get _active;

  /// What the composer has beside its words; nothing for what goes [alone].
  ({List<FileUploadState> tray, List<ChatContextAttachment> context})
  _composerHolds(bool alone) => (
    tray: alone ? const [] : ref.read(attachedFilesProvider),
    context: alone ? const [] : ref.read(contextAttachmentsProvider),
  );

  void _keepWhatWaits() {
    listenSelf((_, _) => _keepSoon());
    ref.listen(queuedDraftAttachmentsProvider, (_, _) => _keepSoon());
    ref.listen(waitingFilesProvider, (_, _) => _keepSoon());
    ref.onDispose(_nobodyWaits);
  }

  /// The chat is closed, and its queue is gone: what is kept of it is in the draft
  /// when that is read next. A batch on its way is too, if it is not sent.
  void _nobodyWaits() {
    for (final batch in _batches.values) {
      batch.queueClosed();
    }
    for (final kept in _kept.values) {
      if (!kept.out) kept.message.leave();
    }
  }

  void _keepSoon() {
    if (_keepDue) return;
    _keepDue = true;
    // A message is queued before its files are.
    scheduleMicrotask(() {
      _keepDue = false;
      if (ref.mounted) _keep();
    });
  }

  void _keep() {
    final waits = {
      for (final queue in state)
        for (final draft in queue.drafts) draft.id,
    };
    for (final id in [..._kept.keys]) {
      if (waits.contains(id)) continue;
      final gone = _kept.remove(id)!;
      if (!gone.out) gone.message.drop();
    }
    _tellLack();
    _under.removeWhere((id, _) => !state.any((queue) => queue.id == id));
    try {
      final queue = _active;
      if (queue != null && queue.drafts.isNotEmpty) _keepIn(queue);
    } catch (error) {
      // They wait on all the same.
      DebugLogger.warning(
        'waiting-messages-not-kept',
        scope: 'chat/draft-queue',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void _keepIn(ChatDraftQueue queue) {
    final container = ref.container;
    if (!container.read(queueIsKeptProvider)) return;
    final from = container.read(composerDraftContextProvider);
    if (from.chatId != queue.chatId) return;
    final held = ref.read(queuedDraftAttachmentsProvider);
    final model = ref.read(selectedModelProvider);
    final windows = container.read(windowsKeepDraftsProvider);
    final stores = windows ? container.read(waitingFilesProvider) : null;
    var before = _under.putIfAbsent(queue.id, () => _last);
    for (final (at, draft) in queue.drafts.indexed) {
      final files = [
        for (final file in chatDraftFiles(queue, draft, held)) ?file?.upload,
      ];
      var kept = _kept[draft.id];
      if (kept == null) {
        final after = queue.drafts
            .skip(at + 1)
            .map((later) => _kept[later.id]?.place)
            .nonNulls
            .firstOrNull;
        kept = _kept[draft.id] = _KeptDraft(
          container.read(sentMessagesProvider).waiting(),
          after == null ? ++_last : (before + after) / 2,
        );
      }
      before = kept.place;
      final beside = [
        ...?stores?.call(queue.kind, files),
        for (final item in draft.contextAttachments)
          StoredComposerContext(item).encode(),
      ];
      final now = [
        from.store,
        draft.text,
        for (final file in files) ...[
          file.storedId,
          file.status,
          file.fileId,
          file.error,
        ],
        ...beside,
      ];
      if (kept.out || kept.isStill(now)) continue;
      kept.was = now;
      kept.message.keep(
        from,
        SentWords(draft.text, plain: windows, place: kept.place),
        items: (known) => !windows && container.read(draftItemsProvider.exists)
            ? container
                  .read(draftItemsProvider)
                  .storedAs(files, draft.contextAttachments, known: known)
            : Future.value(beside),
        model: model == null ? null : storedModel(container.read, model),
        written: _tellLack,
      );
    }
  }

  /// The drafts [ids] of queue [queueId] are about to be sent as one.
  void _batchGoes(String queueId, List<String> ids) {
    _keep();
    final going = [for (final id in ids) ?_kept[id]];
    if (going.isEmpty) return;
    for (final kept in going) {
      kept.out = true;
    }
    _batches[queueId] = ref.container
        .read(sentMessagesProvider)
        .goes([for (final kept in going) kept.message]);
  }

  /// What was sent from queue [queueId] is the send's from now on.
  void _batchLeft(String queueId, List<String> ids) {
    _batches.remove(queueId)?.outOfQueue();
    for (final id in ids) {
      final place = _kept[id]?.place ?? 0;
      if (place > (_under[queueId] ?? 0)) _under[queueId] = place;
    }
  }

  /// The batch of queue [queueId] is over. Not sent, it waits on.
  void _batchOver(String queueId, List<String> ids) {
    final batch = _batches.remove(queueId);
    if (batch == null) return;
    if (!ref.mounted) return batch.notSent();
    for (final id in ids) {
      _kept[id]?.out = false;
    }
    _keepSoon();
  }

  /// The message [draftId], queued just now, is in the stored draft of its chat
  /// still ([WaitingMessage.takesDraft]).
  void takeFromDraft(String draftId) {
    _keep();
    _kept[draftId]?.message.takesDraft = true;
  }

  void _tellLack() {
    if (!ref.mounted) return;
    ref
        .read(queueLacksOneProvider.notifier)
        ._set(_kept.values.any((kept) => kept.message.failed));
  }

  /// Whether all that waits in queue [queueId] is on the disk, tried once more
  /// where it was not: what does as that is known, whatever came or went, or was
  /// changed, meanwhile. A message whose chat was deleted has no place there, and
  /// counts.
  Future<bool> allKept(String queueId) async {
    for (final kept in _kept.values) {
      if (kept.message.failed) kept.was = const [];
    }
    while (true) {
      final asked = _writesOf(queueId);
      await Future.wait([for (final (_, stored) in asked) ?stored]);
      if (ref.mounted &&
          !const ListEquality<Object>().equals(_writesOf(queueId), asked)) {
        continue;
      }
      return asked.every((one) => one.$1 != null && !one.$1!.failed);
    }
  }

  List<(WaitingMessage?, Future<void>?)> _writesOf(String queueId) {
    _keep();
    return [
      for (final queue in state)
        if (queue.id == queueId)
          for (final draft in queue.drafts)
            (_kept[draft.id]?.message, _kept[draft.id]?.message.stored),
    ];
  }

  /// What is kept of [queue]'s messages, once it is written: for who puts them
  /// into their chat's draft, and lets go of these in the same write.
  Future<Set<String>> keptOf(ChatDraftQueue queue) async {
    _keep();
    final kept = [for (final draft in queue.drafts) ?_kept[draft.id]?.message];
    await Future.wait([for (final message in kept) message.stored]);
    return {for (final message in kept) message.id};
  }
}
