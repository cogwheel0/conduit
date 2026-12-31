part of 'turns_service.dart';

/// Files held on this computer ([DirectFilesService]) with the messages that
/// wait in a queue. Their bytes stay where they are held; the queue names
/// them by their ids, and they are read when their batch goes.
///
/// Whoever ends a message's wait (its batch went, it was removed, its chat or
/// its queue is gone) does not let its files go: which ones still wait is
/// worked out from the queues themselves ([_settleQueuedFiles]).
extension _QueuedFiles on TurnsService {
  /// The states the queue keeps for the files of [request] held here, by id,
  /// judged for [model] beside those already waiting in [scope]'s queue: all
  /// that wait go as one message.
  Map<String, FileUploadState> _heldForQueue(
    QueueAdd request,
    ProviderContainer scope,
    Model? model,
  ) {
    final store = _directFiles;
    if (!request.fileIds.any(DirectFilesService.holds) &&
        (store == null || model == null || !_anyHeldWaits(scope))) {
      return const {};
    }
    if (store == null || model == null) {
      throw TurnsService._directFilesElsewhere;
    }
    return store.forQueue(
      request.fileIds,
      model: model,
      chatId: request.chatId,
      beside: _waitingBeside(scope, store.limitsFor(model)),
    );
  }

  Iterable<FileUploadState> _waitingIn(ProviderContainer scope) {
    final queue = scope.read(activeChatDraftQueueProvider);
    return scope
        .read(queuedDraftAttachmentsProvider)
        .where((file) => file.queueId == queue?.id)
        .map((file) => file.upload);
  }

  bool _anyHeldWaits(ProviderContainer scope) =>
      _waitingIn(scope).any(_isHeldHere);

  /// What waits in [scope]'s own queue and counts against [limits] as its batch
  /// goes: the files held here, and pictures sent inline.
  List<DirectTrayFile> _waitingBeside(
    ProviderContainer scope,
    DirectAttachmentLimits? limits,
  ) => <DirectTrayFile>[
    for (final file in _waitingIn(scope))
      if (_isHeldHere(file))
        DirectTrayFile(
          name: file.fileName,
          isImage: file.isImage ?? false,
          bytes: file.fileSize,
        )
      else if (limits != null)
        ?DirectFilesService.inlinePicture(file.fileId ?? '', limits),
  ];

  static bool _isHeldHere(FileUploadState file) =>
      DirectFilesService.holds(file.fileId ?? '');

  /// Refuses to stop the running answer for a queued message whose files the
  /// model shown now does not take, as its send would.
  Future<void> _refuseSendNowFiles(
    _ChatSession session,
    String draftId,
  ) async {
    final scope = session.scope.container;
    final queue = scope.read(activeChatDraftQueueProvider);
    final draft = queue?.draftById(draftId);
    if (queue == null || draft == null) return;
    final files = <FileUploadState>[
      for (final file in chatDraftFiles(
        queue,
        draft,
        scope.read(queuedDraftAttachmentsProvider),
      ))
        if (file != null && _isHeldHere(file.upload)) file.upload,
    ];
    if (files.isEmpty) return;
    final account = AccountScope.capture(_container);
    final model =
        await _shownModel(session) ?? scope.read(selectedModelProvider);
    account.require('the model was read');
    try {
      if (model == null) throw TurnsService._directFilesElsewhere;
      _directFiles!.forQueue(
        <String>[for (final file in files) file.fileId!],
        model: model,
        chatId: session.chatId,
      );
    } on RpcError catch (error) {
      if (_queuedFileRefusal(error, files) case final refused?) {
        throw OpenChatSend.fileRefused(refused.refusal);
      }
      rethrow;
    }
  }

  /// A batch's files as its send takes them: those held here read for
  /// [model], the others as they are. Refused with the core's own reason for
  /// a file, which the queue keeps for the person.
  Future<DirectTurnFiles?> _batchFiles(
    _ChatSession session,
    List<String> fileIds,
    List<FileUploadState> states, {
    required Model model,
  }) async {
    if (!fileIds.any(DirectFilesService.holds)) return null;
    try {
      final read = await _directFiles!.forTurn(
        fileIds,
        model: model,
        chatId: session.chatId,
      );
      return DirectTurnFiles(
        attachmentIds: read.attachmentIds,
        states: <FileUploadState>[
          ...read.states,
          for (final state in states)
            if (!_isHeldHere(state)) state,
        ],
      );
    } on RpcError catch (error, stackTrace) {
      if (_queuedFileRefusal(error, states) case final refused?) {
        Error.throwWithStackTrace(refused, stackTrace);
      }
      rethrow;
    }
  }

  /// Why [error] of the held files refused one of [files]; null when it is
  /// not about a file.
  _QueuedFileRefused? _queuedFileRefusal(
    RpcError error,
    List<FileUploadState> files,
  ) {
    final name = directShownFileName(
      files
          .where((file) => file.fileId == error.args['fileId'])
          .firstOrNull
          ?.fileName,
    );
    final limit = int.tryParse(error.args['limit'] ?? '');
    final refusal = switch (error.args['reason']) {
      'heldForAnother' || 'notDevice' => FileRefusal(
        FileRefusalReason.attachedForAnotherModel,
        name: name,
      ),
      'heldFileGone' => FileRefusal(
        FileRefusalReason.fileUnreadable,
        name: name,
      ),
      'unsupportedDocument' => FileRefusal(
        FileRefusalReason.fileUnsupported,
        name: name,
      ),
      'noImages' => const FileRefusal(FileRefusalReason.modelReadsNoImages),
      'tooManyDocuments' => FileRefusal(
        FileRefusalReason.tooManyFiles,
        limit: limit,
      ),
      'tooManyImages' => FileRefusal(
        FileRefusalReason.tooManyImages,
        limit: limit,
      ),
      'documentTooLarge' => FileRefusal.over(
        FileRefusalReason.fileTooLarge,
        limit ?? 0,
        name: name,
      ),
      'pdfsTooLarge' || 'imagesTooLarge' => FileRefusal.over(
        FileRefusalReason.tooLargeTogether,
        limit ?? 0,
      ),
      _ => null,
    };
    return refusal == null ? null : _QueuedFileRefused(refusal);
  }

  /// How the files of a message that waits are stored, by what is known now: one
  /// held here by the drafts' own copy, or while there is none by its name, to be
  /// attached again. [owner] is the account whose chat it is.
  List<String> Function(ChatDraftQueueChat, List<FileUploadState>)
  _waitingFilesOf(String? owner) =>
      (kind, files) => [
        for (final file in files)
          StoredComposerFile(
            name: file.fileName,
            size: file.fileSize,
            kept: _queuedCopies[file.fileId],
            fileId: _isHeldHere(file) ? null : file.fileId,
            failed: _isHeldHere(file) && _queuedCopies[file.fileId] == null,
            isImage: file.isImage,
            destination: _isHeldHere(file)
                ? AttachmentDestination.device
                : kind == ChatDraftQueueChat.libreChat
                ? AttachmentDestination.libreChat
                : AttachmentDestination.openWebUi,
            account: owner,
          ).encode(),
      ];

  /// Gives the drafts a copy of each of [files], which wait in [session]: what is
  /// held here goes with this run.
  void _copyQueued(_ChatSession session, Iterable<FileUploadState> files) {
    final items = draftItems;
    if (items == null ||
        !session.scope.container.read(queueIsKeptProvider)) {
      return;
    }
    for (final file in files) {
      final id = file.fileId!;
      // It waits in another message, too.
      if (_queuedCopies.containsKey(id) || _copying.containsKey(id)) continue;
      _copying[id] = _copyOne(session, file, items).whenComplete(() {
        _copying.remove(id);
      });
    }
  }

  Future<void> _copyOne(
    _ChatSession session,
    FileUploadState file,
    DraftItemsService items,
  ) async {
    try {
      final copy = await items.keep(file.fileName, file.file.openRead());
      if (_disposed || !_queuedFiles.contains(file.fileId)) {
        await items.letGo([copy]);
        return;
      }
      _queuedCopies[file.fileId!] = copy;
      if (!session.scope.isDisposed) {
        session.scope.container.invalidate(waitingFilesProvider);
      }
    } on Object catch (error) {
      DebugLogger.warning(
        'waiting-file-not-copied',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// The ids of the files that messages name: those that wait in an open queue,
  /// and those `queue.restore` can bring back, in a chat that is open or, with
  /// [closedToo], can be opened again.
  Set<String?> _namedFiles({bool closedToo = false}) {
    final now = _now();
    return <String?>{
      for (final session in _sessions)
        if (!session.scope.isDisposed)
          for (final file in session.scope.container.read(
            queuedDraftAttachmentsProvider,
          ))
            file.upload.fileId,
      for (final kept in _removedDrafts.values)
        if (kept.restorable(now) &&
            (closedToo || _sessionOf(kept.chatId) != null))
          for (final file in kept.files) file.upload.fileId,
    };
  }

  /// Lets go of each queued file no message names any more: none that waits
  /// in an open queue, and none `queue.restore` can still bring back. A
  /// batch leaves its queue only once the core has read its files. Asked
  /// after every change to either; worked out once those of this moment are
  /// all made.
  void _settleQueuedFiles() {
    if (_queuedFiles.isEmpty || _settlingFiles) return;
    _settlingFiles = true;
    scheduleMicrotask(() {
      _settlingFiles = false;
      if (_disposed) return;
      final gone = _queuedFiles.difference(_namedFiles(closedToo: true));
      if (gone.isEmpty) return;
      _queuedFiles.removeAll(gone);
      final copies = [
        for (final id in gone) ?_queuedCopies.remove(id),
      ];
      // A row that names one has it still.
      if (copies.isNotEmpty) unawaited(draftItems?.letGo(copies));
      unawaited(_directFiles?.release(gone.nonNulls));
    });
  }

  /// [_settleQueuedFiles] once a message removed now can no longer be put
  /// back.
  void _settleAfterRestoreWindow() {
    if (_queuedFiles.isEmpty) return;
    unawaited(
      _pause(_restoreWindow + const Duration(milliseconds: 1)).then(
        (_) => _settleQueuedFiles(),
      ),
    );
  }
}

/// A queued file its batch's send does not take.
final class _QueuedFileRefused implements FileRefusalException {
  const _QueuedFileRefused(this.refusal);

  @override
  final FileRefusal refusal;

  @override
  String toString() => '$refusal';
}
