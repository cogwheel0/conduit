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
    if (!request.fileIds.any(DirectFilesService.holds)) return const {};
    final store = _directFiles;
    if (store == null || model == null) {
      throw TurnsService._directFilesElsewhere;
    }
    return store.forQueue(
      request.fileIds,
      model: model,
      chatId: request.chatId,
      beside: _waitingHere(scope),
    );
  }

  /// The files held here that wait in [scope]'s own queue.
  List<DirectTrayFile> _waitingHere(ProviderContainer scope) {
    final queue = scope.read(activeChatDraftQueueProvider);
    return <DirectTrayFile>[
      for (final file in scope.read(queuedDraftAttachmentsProvider))
        if (file.queueId == queue?.id && _isHeldHere(file.upload))
          DirectTrayFile(
            name: file.upload.fileName,
            isImage: file.upload.isImage ?? false,
            bytes: file.upload.fileSize,
          ),
    ];
  }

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
      final now = _now();
      final named = <String?>{
        for (final session in _sessions)
          if (!session.scope.isDisposed)
            for (final file in session.scope.container.read(
              queuedDraftAttachmentsProvider,
            ))
              file.upload.fileId,
        for (final kept in _removedDrafts.values)
          if (kept.restorable(now))
            for (final file in kept.files) file.upload.fileId,
      };
      final gone = _queuedFiles.difference(named);
      if (gone.isEmpty) return;
      _queuedFiles.removeAll(gone);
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
