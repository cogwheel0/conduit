part of 'chat_draft_queue.dart';

/// Whether what waits in the open chat is there again after the app was ended.
/// Not in a temporary or another person's chat, nor yet in one that only a host's
/// window or page shows, in a scope of its own.
final queueIsKeptProvider = Provider<bool>((ref) {
  if (ref.watch(windowsKeepDraftsProvider)) return false;
  final place = ref.watch(composerDraftContextProvider);
  return !place.temporary && place.store != null;
});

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
      final now = [
        from.store,
        draft.text,
        for (final file in files) ...[
          file.storedId,
          file.status,
          file.fileId,
          file.error,
        ],
        for (final item in draft.contextAttachments) item.id,
      ];
      if (kept.out || kept.isStill(now)) continue;
      kept.was = now;
      kept.message.keep(
        from,
        SentWords(draft.text, place: kept.place),
        items: (known) => container.read(draftItemsProvider.exists)
            ? container
                  .read(draftItemsProvider)
                  .storedAs(files, draft.contextAttachments, known: known)
            : Future.value([
                for (final item in draft.contextAttachments)
                  StoredComposerContext(item).encode(),
              ]),
        model: model == null ? null : storedModel(container.read, model),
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
    if (_batches.remove(queueId) == null) return;
    for (final id in ids) {
      _kept[id]?.out = false;
    }
    _keepSoon();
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
