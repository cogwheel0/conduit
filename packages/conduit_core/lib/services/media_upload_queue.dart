part of 'media_upload.dart';

typedef _UploadFileIdentity = ({int fileSize, String checksum});

Future<_UploadFileIdentity> _streamUploadFileIdentity(File file) async {
  final initialType = await FileSystemEntity.type(
    file.path,
    followLinks: false,
  );
  if (initialType != FileSystemEntityType.file) {
    throw FileSystemException('Upload source is not a regular file', file.path);
  }
  final before = await file.stat();
  final checksum = (await sha256.bind(file.openRead()).first).toString();
  final finalType = await FileSystemEntity.type(file.path, followLinks: false);
  final after = await file.stat();
  if (finalType != FileSystemEntityType.file ||
      before.type != after.type ||
      before.size != after.size ||
      before.mode != after.mode ||
      before.modified != after.modified ||
      before.changed != after.changed) {
    throw FileSystemException(
      'Upload source changed while its durable identity was captured',
      file.path,
    );
  }
  return (fileSize: after.size, checksum: checksum);
}

/// Atomically replaces an app-owned staging file with its converted upload
/// bytes while preserving the original durable cleanup path.
///
/// Conversion normally produces a separate system-temp file. Persisting that
/// path would make a restored terminal queue row unable to clean the original
/// native-paste/App-Intent/App-Group source. A sibling copy keeps the final
/// rename on the staging volume, then removes the now-empty conversion temp
/// directory. Non-owned sources are left untouched and use the normal temp
/// path flow.
Future<OwnedStagingConversionReplacementResult>
replaceOwnedStagingFileWithConvertedUpload({
  required String originalPath,
  required String convertedPath,
  StagingFileCopy? copyFile,
  bool Function()? canReplace,
}) async {
  final ownership = await classifyShareStagingPath(originalPath);
  if (canReplace?.call() == false) {
    return OwnedStagingConversionReplacementResult.failed;
  }
  switch (ownership) {
    case ShareStagingPathOwnership.notOwned:
      return OwnedStagingConversionReplacementResult.notOwned;
    case ShareStagingPathOwnership.indeterminate:
      return OwnedStagingConversionReplacementResult.failed;
    case ShareStagingPathOwnership.owned:
      break;
  }

  final converted = await resolveConvertedUploadFile(convertedPath);
  if (canReplace?.call() == false) {
    return OwnedStagingConversionReplacementResult.failed;
  }
  if (converted == null) {
    DebugLogger.warning(
      'owned-staging-conversion-path-rejected',
      scope: 'media/upload',
      data: {'fileName': path.basename(convertedPath)},
    );
    return OwnedStagingConversionReplacementResult.failed;
  }

  final original = File(originalPath);
  final replacement = File('$originalPath.${const Uuid().v4()}.replacement');
  try {
    if (copyFile != null) {
      await copyFile(converted, replacement.path);
    } else {
      await converted.copy(replacement.path);
    }
    if (canReplace?.call() == false) {
      if (await replacement.exists()) await replacement.delete();
      return OwnedStagingConversionReplacementResult.failed;
    }
    // The final operation-identity admission and pathname replacement must be
    // one synchronous turn. Awaiting an async rename here lets a newer upload
    // re-stage [originalPath] after admission and then be overwritten by this
    // retired conversion.
    replacement.renameSync(original.path);
  } catch (error, stackTrace) {
    try {
      if (await replacement.exists()) await replacement.delete();
    } catch (_) {}
    DebugLogger.error(
      'owned-staging-conversion-replacement-failed',
      scope: 'media/upload',
      error: error,
      stackTrace: stackTrace,
      data: {'fileName': original.uri.pathSegments.last},
    );
    return OwnedStagingConversionReplacementResult.failed;
  }

  // [converted] was validated above as the exact regular conversion artifact.
  // Delete only that file and then its now-empty parent; never recursively
  // remove a caller-derived directory.
  try {
    await converted.delete();
    await converted.parent.delete();
  } catch (error) {
    DebugLogger.warning(
      'owned-staging-conversion-temp-cleanup-deferred',
      scope: 'media/upload',
      data: {
        'fileName': original.uri.pathSegments.last,
        'error': error.toString(),
      },
    );
  }
  return OwnedStagingConversionReplacementResult.replaced;
}

extension _UploadExecution on MediaUploadCoordinator {
  /// The files of every chat's box.
  Iterable<FileUploadState> get _everywhere => _box.everywhere;

  AttachedFilesNotifier get _box {
    // As the open chat has it now.
    _ref.read(attachedFilesProvider);
    return _ref.read(attachedFilesProvider.notifier);
  }

  /// The chat of [files] is deleted: they go as if each was taken out.
  void _forget(List<FileUploadState> files) {
    _deleteUnsentCopies(files);
    for (final file in files) {
      final path = file.file.path;
      if (file.isRemote || _currentAttachment(path) != null) continue;
      if (_sentHolds(path)) {
        _removedWhileSent.add(path);
        continue;
      }
      unawaited(
        cancelUploadsForFile(path, givenUp: true).catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          DebugLogger.error(
            'deleted-chat-attachment-cleanup-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    }
  }

  /// A chat whose send refuses its message: its files go nowhere. A new chat
  /// is refused by LibreChat, or as a temporary one its account may not have,
  /// whether or not its model is chosen. Hermes's own refusal is said where its
  /// files are prepared. Asked once, as the file is attached: what was attached
  /// before a right went is on its way or there already.
  void _throwIfSendRefused(Conversation? chat, Model? model) {
    if (chat == null && refusedAsTemporary(_ref.read, model)) {
      throw const AttachmentRouteRefusedException(
        ChatSendRefusal.temporaryChatNotAllowed,
      );
    }
    if (chat == null && (model == null || !isLibreChatModel(model))) return;
    final route = attachmentRouteForChat(_ref, chat: chat, model: model);
    final refusal = route.sendRefusal;
    if (refusal != null &&
        (route.destination == AttachmentDestination.refused ||
            isDirectLocalConversation(chat))) {
      throw AttachmentRouteRefusedException(refusal);
    }
  }

  /// The chat of the file at [filePath], and its model once one is chosen: with
  /// none, nobody knows where the file goes. Left for another chat, the file
  /// waits with its own, whatever is chosen there: whether that is the open one
  /// is asked again after each wait. Throws when it is taken off, or its chat
  /// goes. [refused]: the [openChatModelStandingProvider] the chat has no model
  /// with.
  Future<({Conversation? chat, Model model})> _modelOnceChosen(
    String filePath,
    UploadAttempt inflight, {
    Object? refused,
  }) async {
    while (true) {
      final done = Completer<void>();
      void look() {
        final over =
            inflight.isCancelled ||
            (refused == null
                    ? _ref.read(selectedModelProvider) != null
                    : _ref.read(openChatModelStandingProvider) != refused) &&
                _box.isInOpenChat(inflight.attachmentOwner);
        // Asking can bring the box up to date, which calls this again.
        if (over && !done.isCompleted) done.complete();
      }

      // Through the container: Riverpod pauses the listeners of a provider
      // nothing listens to.
      final heard = [
        _ref.container.listen(selectedModelProvider, (_, _) => look()),
        _ref.container.listen(attachedFilesProvider, (_, _) => look()),
        _ref.container.listen(activeConversationProvider, (_, _) => look()),
        if (refused != null)
          _ref.container.listen(
            openChatModelStandingProvider,
            (_, _) => look(),
          ),
      ];
      inflight.abortRequest = look;
      look();
      try {
        await done.future;
      } finally {
        for (final subscription in heard) {
          subscription.close();
        }
        inflight.abortRequest = null;
      }
      _throwIfOperationNotActive(filePath, inflight);
      if (!_box.isInOpenChat(inflight.attachmentOwner)) continue;
      final chat = _ref.read(activeConversationProvider);
      final standing = _ref.read(openChatModelStandingProvider);
      try {
        final model = await _modelWhileShown(chat, inflight);
        _throwIfOperationNotActive(filePath, inflight);
        if (model != null &&
            _box.isInOpenChat(inflight.attachmentOwner) &&
            _isOpen(chat)) {
          return (chat: chat, model: model);
        }
      } on ChatBackendNotReadyException catch (error) {
        if (!error.reason.isModelGone) rethrow;
        refused = standing;
      }
    }
  }

  bool _isOpen(Conversation? chat) {
    final open = _ref.read(activeConversationProvider);
    return chat == null || open == null
        ? identical(chat, open)
        : conversationScopedId(chat) == conversationScopedId(open);
  }

  /// [chatTurnModel] of [chat], the open one; null when it is left before that
  /// is known, with the file at [inflight] put aside.
  Future<Model?> _modelWhileShown(
    Conversation? chat,
    UploadAttempt inflight, [
    FutureOr<Model?>? asked,
  ]) async {
    try {
      return await (asked ?? chatTurnModel(_ref, chat));
    } on ChatSendNotSent {
      if (!_box.isInOpenChat(inflight.attachmentOwner)) return null;
      rethrow;
    }
  }

  DirectModelSource? _directSourceOf(Model? model) => model == null
      ? null
      : _ref.read(directModelRegistryProvider).resolve(model)?.source;

  Future<void> _uploadInner({
    required String filePath,
    required String fileName,
    required int? fileSize,
    required String? mimeType,
    required String? checksum,
    required NativeShareUploadIdentity? nativeShareIdentity,
    void Function(UploadAttempt)? onLocalOwnershipAcquired,
    void Function(UploadAttempt)? onQueueOwnershipAcquired,
    required UploadAttempt inflight,
  }) async {
    _throwIfOperationNotActive(filePath, inflight);
    final lowerName = fileName.toLowerCase();
    final bool isImage = allSupportedImageFormats.any(lowerName.endsWith);

    // The model decides where the file goes: that of the chat it was added in.
    final left = _box.leftIn(inflight.attachmentOwner);
    var chat = left == null ? _ref.read(activeConversationProvider) : left.chat;
    // One tried again has its place, and a share is not taken without a model.
    final mayWait = nativeShareIdentity == null && inflight.attachedFor == null;
    Model? known;
    Object? refused;
    // As it is before the question: what changes meanwhile is asked past.
    final standing = left == null && mayWait
        ? _ref.read(openChatModelStandingProvider)
        : null;
    try {
      final asked =
          nativeShareIdentity?.model ??
          (left == null ? chatTurnModel(_ref, chat) : left.model);
      known = asked is Future<Model?>
          ? await _modelWhileShown(chat, inflight, asked)
          : asked;
    } on ChatBackendNotReadyException catch (error) {
      if (!mayWait || !error.reason.isModelGone) rethrow;
      refused = standing;
    }
    _throwIfOperationNotActive(filePath, inflight);
    final waits = known == null && mayWait;
    if (waits) {
      if (left == null && refused == null) _throwIfSendRefused(chat, null);
      onLocalOwnershipAcquired?.call(inflight);
      _captureCurrentAttachment(filePath, inflight);
      inflight.markAccepted();
    }
    final chosen = waits
        ? await _modelOnceChosen(filePath, inflight, refused: refused)
        : null;
    if (chosen != null) chat = chosen.chat;
    final selectedModel = chosen?.model ?? known;
    inflight.askedOf = selectedModel?.id;
    final place = attachedForNow(_ref.read, selectedModel);
    if ((inflight.attachedFor ??= place) != place) {
      throw OtherModelFileException(fileName);
    }
    if (nativeShareIdentity != null &&
        nativeShareOwnership(
              selectedModel,
              directSource: _directSourceOf(selectedModel),
            ) !=
            NativeShareOwnership.durableQueue) {
      throw const NativeShareDurableOwnershipUnavailable();
    }
    if (left == null || waits || chat != null) {
      _throwIfSendRefused(chat, selectedModel);
    }
    // Its chat can be left from here on, and another model selected.
    Model? modelNow() => _box.isAside(inflight.attachmentOwner)
        ? selectedModel
        : _ref.read(selectedModelProvider);
    if (selectedModel != null && isHermesModel(selectedModel)) {
      // An Open WebUI (or any other server's) chat is pushed with its
      // messages' files: refused before anything of the file is read.
      _throwIfHermesFilesRefusedIn(chat, inflight);
      await _localAttachmentPreparationLock.synchronized(() async {
        _throwIfOperationNotActive(filePath, inflight);
        _throwIfHermesFilesRefusedIn(chat, inflight);
        // A local attachment must never fall through to a different backend
        // after a model switch: it may contain private bytes intended only for
        // the selected Hermes connection.
        final currentModel = modelNow();
        if (currentModel == null || !isHermesModel(currentModel)) {
          throw const HermesChatInputException(
            FileRefusal(FileRefusalReason.attachedElsewhere),
          );
        }
        onLocalOwnershipAcquired?.call(inflight);
        _captureCurrentAttachment(filePath, inflight);
        _throwIfOperationNotActive(filePath, inflight);
        await _prepareHermesAttachment(
          filePath: filePath,
          fileName: fileName,
          isImage: isImage,
          inflight: inflight,
        );
        _throwIfOperationNotActive(filePath, inflight);
        inflight.markAccepted();
      });
      _throwIfOperationNotActive(filePath, inflight);
      return;
    }
    if (selectedModel != null && isLibreChatModel(selectedModel)) {
      // The LibreChat account the file was attached under: it goes to that
      // account's server or nowhere.
      final accountId = _ref.read(activeLibreChatAccountProvider)?.id;
      await _localAttachmentPreparationLock.synchronized(() async {
        _throwIfOperationNotActive(filePath, inflight);
        // The file goes to the LibreChat server the selected model belongs
        // to; a model or account switch while it waited must not send it
        // elsewhere.
        final currentModel = modelNow();
        if (currentModel == null || !isLibreChatModel(currentModel)) {
          throw const LibreChatApiException(
            message: 'The selected model changed while preparing this file.',
          );
        }
        _throwIfLibreChatAccountChanged(accountId);
        onLocalOwnershipAcquired?.call(inflight);
        _captureCurrentAttachment(filePath, inflight);
        _throwIfOperationNotActive(filePath, inflight);
        await _uploadLibreChatAttachment(
          filePath: filePath,
          fileName: fileName,
          mimeType: mimeType,
          isImage: isImage,
          model: currentModel,
          accountId: accountId,
          inflight: inflight,
        );
        _throwIfOperationNotActive(filePath, inflight);
        inflight.markAccepted();
      });
      _throwIfOperationNotActive(filePath, inflight);
      return;
    }
    // A file goes where the model it was attached for has it, whatever model is
    // chosen while it waits: one attached for a model of this device is never
    // uploaded. The send refuses what its model cannot read.
    if (selectedModel != null &&
        place.destination == AttachmentDestination.device) {
      await _localAttachmentPreparationLock.synchronized(() async {
        _throwIfOperationNotActive(filePath, inflight);
        final directBinding = _ref
            .read(directModelRegistryProvider)
            .resolve(selectedModel);
        if (directBinding == null) {
          throw const DirectChatInputException(kDirectModelUnavailableMessage);
        }
        onLocalOwnershipAcquired?.call(inflight);
        _captureCurrentAttachment(filePath, inflight);
        _throwIfOperationNotActive(filePath, inflight);
        await _prepareDirectAttachment(
          filePath: filePath,
          fileName: fileName,
          isImage: isImage,
          limits: directAttachmentLimits(
            images: selectedModel.isMultimodal == true,
            pdfInput: selectedModel.capabilities?['pdf_input'] == true,
            maxImages: effectiveDirectMaxImagesPerRequest(
              adapterKey: directBinding.adapterKey,
              configured: _ref.read(directMaxImagesPerRequestProvider),
            ),
          ),
          inflight: inflight,
        );
        _throwIfOperationNotActive(filePath, inflight);
        inflight.markAccepted();
      });
      _throwIfOperationNotActive(filePath, inflight);
      return;
    }

    // Upload all files (including images) to the server — mirrors OpenWebUI:
    // images go to /api/v1/files/ and the server resolves them when sending to
    // the LLM. The queue is owned by attachmentUploadQueueProvider (one
    // fully-initialized instance per active server); awaiting `.future` avoids
    // the enqueue-before-load race and gives a queue already wired to the
    // active server's API + Drift table.
    final uploader = _ref.read(attachmentUploadQueueProvider);
    if (uploader == null) {
      throw Exception('API not available');
    }
    // Capture the OpenWebUI owner when this upload commits to the server path,
    // not when it later reaches a terminal queue snapshot. An account switch
    // during upload must never place the old response bytes in the new owner's
    // image cache. Local/direct routes intentionally do not initialize the API.
    final uploadApi = _ref.read(apiServiceProvider);
    final cacheEpoch = _ref.read(openWebUiAuthSessionEpochProvider);
    final fileCacheOwnership = uploadApi == null
        ? null
        : captureOpenWebUiCacheOwnership(
            _ref,
            api: uploadApi,
            requireAuthenticated: false,
          );
    // Wait for the queue's initial Drift load before enqueueing. `ready` is
    // owned by the queue instance, so awaiting it cannot hang if the owning
    // provider rebuilds on a server switch (unlike a FutureProvider.future).
    await uploader.ready;
    _throwIfOperationNotActive(filePath, inflight);

    // As above, asked once: what was attached before the right went still goes,
    // a share's file that an earlier attempt queued too.
    final durableKey = nativeShareIdentity == null
        ? null
        : nativeShareReceiptKey(nativeShareIdentity);
    if (durableKey == null ||
        !uploader.queue.any((item) => item.durableKey == durableKey)) {
      // A share has waited for it, once for all its files.
      if (nativeShareIdentity == null) {
        await accountPermissionsRead(_ref.read);
        _throwIfOperationNotActive(filePath, inflight);
      }
      if (!_ref.read(openWebUiAttachingSwitchedOnProvider)) {
        throw const UploadsNotAllowedException();
      }
    }

    // For images: convert unsupported formats to JPEG for compatibility.
    String uploadPath = filePath;
    String uploadFileName = fileName;
    String? uploadMimeType = mimeType;
    String? convertedTempPath;
    final pickedConversion = isImage && await _isPickedConversion(filePath);
    _throwIfOperationNotActive(filePath, inflight);
    if (isImage && !pickedConversion) {
      if (convertsImageForUpload(lowerName, fileSize ?? 0)) {
        var convertedPath = await _convertImage(filePath);
        if (!_isOperationActive(filePath, inflight)) {
          if (convertedPath != null) {
            await cleanupTerminalAttachmentFile(convertedPath);
          }
          throw const MediaUploadCancelledException();
        }
        if (convertedPath != null &&
            !await _keepsConversion(fileName, filePath, convertedPath)) {
          await cleanupTerminalAttachmentFile(convertedPath);
          _throwIfOperationNotActive(filePath, inflight);
          convertedPath = null;
        }
        if (convertedPath != null) {
          final replacementResult =
              await _ref.read(ownedStagingConversionReplacerProvider)(
                originalPath: filePath,
                convertedPath: convertedPath,
                canReplace: () => _isOperationActive(filePath, inflight),
              );
          if (!_isOperationActive(filePath, inflight)) {
            await cleanupTerminalAttachmentFile(convertedPath);
            throw const MediaUploadCancelledException();
          }
          switch (replacementResult) {
            case OwnedStagingConversionReplacementResult.replaced:
              // The durable queue row keeps pointing at the app-owned path, so
              // restored cleanup can release it after a process death.
              uploadPath = filePath;
              break;
            case OwnedStagingConversionReplacementResult.notOwned:
              uploadPath = convertedPath;
              convertedTempPath = convertedPath;
              break;
            case OwnedStagingConversionReplacementResult.failed:
              // Never trade a durable owned path for a conversion temp path
              // when replacement was attempted but failed. Uploading the
              // original preserves restart cleanup and retry ownership.
              uploadPath = filePath;
              final convertedCleaned = await cleanupTerminalAttachmentFile(
                convertedPath,
              );
              _throwIfOperationNotActive(filePath, inflight);
              if (!convertedCleaned) {
                DebugLogger.warning(
                  'failed-conversion-temp-cleanup-deferred',
                  scope: 'media/upload',
                  data: {'fileName': fileName},
                );
              }
              break;
          }
          if (replacementResult !=
              OwnedStagingConversionReplacementResult.failed) {
            final baseName = fileName.contains('.')
                ? fileName.substring(0, fileName.lastIndexOf('.'))
                : fileName;
            uploadFileName = '$baseName.jpg';
            uploadMimeType = 'image/jpeg';
          }
        }
      }
    }

    // Capture the exact bytes the durable row will upload. The SHA-256 stream
    // is memory-bounded for large iOS photos/documents and lets restore-time
    // cleanup reject a pathname that was replaced while the app was dead.
    final int queuedFileSize;
    // Failed, a file is what it was before it was converted, as the attachment
    // still points at that: another try converts it again.
    final ({String name, int size}) source;
    final String queuedChecksum;
    final String id;
    final bool insertedQueueRow;
    var durableOwnershipEstablished = false;
    var durableOwnershipReleased = false;
    try {
      final identity = await _streamUploadFileIdentity(File(uploadPath));
      queuedFileSize = identity.fileSize;
      queuedChecksum = identity.checksum;
      source = convertedTempPath == null
          ? (name: uploadFileName, size: queuedFileSize)
          : (name: fileName, size: await File(filePath).length());
      _throwIfOperationNotActive(filePath, inflight);
      if (checksum != null && checksum != queuedChecksum) {
        DebugLogger.warning(
          'upload-source-checksum-refreshed',
          scope: 'media/upload',
          data: {'fileName': uploadFileName},
        );
      }

      // Once durable acquisition begins, cancellation must wait for a handler
      // that can retire/tombstone the held row before any owned path is
      // unlinked. The owner hold itself is memory-only and cannot close this
      // crash window.
      inflight.expectCancelHandler();
      final enqueueResult = await uploader.enqueueOrJoin(
        filePath: uploadPath,
        sourcePath: uploadPath == filePath ? null : filePath,
        fileName: uploadFileName,
        fileSize: queuedFileSize,
        mimeType: uploadMimeType,
        checksum: queuedChecksum,
        holdForOwner: true,
        durableKey: durableKey,
        receiptHeld: durableKey != null,
      );
      id = enqueueResult.item.id;
      insertedQueueRow = enqueueResult.inserted;
      // Joinability must consult the queue's synchronous snapshot. Another
      // queue listener can observe a terminal publication and immediately
      // request a retry before this controller's stream listener runs.
      inflight.bindQueueItem(uploader, id);
      if (durableKey != null) {
        inflight.setNativeReceipt(durableKey);
      }
      durableOwnershipEstablished = true;
      await inflight.installCancelHandler(() async {
        var cancellationPersisted = false;
        try {
          cancellationPersisted = await uploader.cancel(id);
        } catch (error, stackTrace) {
          DebugLogger.error(
            'cancelled-held-upload-tombstone-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id, 'fileName': uploadFileName},
          );
        }
        if (!cancellationPersisted) return;

        final sourceCleaned = await _cleanupAttachmentForGeneration(
          targetPath: filePath,
          ownershipPath: filePath,
          inflight: inflight,
          fencePathIdentity: true,
        );
        if (!sourceCleaned) return;
        if (convertedTempPath != null) {
          final tempCleaned = await _cleanupAttachmentForGeneration(
            targetPath: convertedTempPath,
            ownershipPath: filePath,
            inflight: inflight,
            fencePathIdentity: false,
          );
          if (!tempCleaned) return;
        }
        try {
          await uploader.acknowledgeTerminal(id);
          durableOwnershipReleased = true;
        } catch (error, stackTrace) {
          // The cancelled row remains the durable cleanup owner. Restore will
          // observe the now-absent source and retry only the acknowledgement.
          DebugLogger.error(
            'cancelled-held-upload-acknowledgement-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id, 'fileName': uploadFileName},
          );
        }
      });
      if (!_isOperationActive(filePath, inflight)) {
        await inflight.cancel();
        throw const MediaUploadCancelledException();
      }
    } catch (_) {
      if (!durableOwnershipEstablished) {
        inflight.resolveCancelHandlerUnavailable();
      }
      if (convertedTempPath != null &&
          (!durableOwnershipEstablished || durableOwnershipReleased)) {
        try {
          await cleanupTerminalAttachmentFile(convertedTempPath);
        } catch (_) {}
      }
      rethrow;
    }

    final completer = Completer<void>();
    final displayFileName = uploadFileName;
    final tempFilePath = uploadPath != filePath ? uploadPath : null;

    QueuedAttachment? terminalEntryForFinalization;
    Future<void>? terminalFinalization;
    Future<void> finalizeTerminalOwnership({QueuedAttachment? terminalEntry}) {
      terminalEntryForFinalization ??= terminalEntry;
      return terminalFinalization ??= () async {
        final entry = terminalEntryForFinalization;
        if (isImage &&
            _isLatestGeneration(filePath, inflight) &&
            entry?.status == QueuedAttachmentStatus.completed &&
            entry?.fileId != null) {
          try {
            final bytes = await _ref.read(uploadImagePrecacheReaderProvider)(
              uploadPath,
              kUploadImagePrecacheMaxBytes,
            );
            if (bytes != null && _isLatestGeneration(filePath, inflight)) {
              _cacheImage(entry!.fileId!, bytes, uploadApi, cacheEpoch);
            }
          } catch (error, stackTrace) {
            DebugLogger.error(
              'terminal-image-precache-failed',
              scope: 'media/upload',
              error: error,
              stackTrace: stackTrace,
              data: {'fileName': displayFileName},
            );
          }
        }

        // Keep the durable terminal row until every app-owned source/temp path
        // is confirmed absent. A failed cleanup is retried when this server's
        // queue is restored on a later launch.
        if (tempFilePath != null) {
          final tempCleaned = await _cleanupAttachmentForGeneration(
            targetPath: tempFilePath,
            ownershipPath: filePath,
            inflight: inflight,
            fencePathIdentity: false,
          );
          if (!tempCleaned) {
            DebugLogger.warning(
              'terminal-upload-cleanup-deferred',
              scope: 'media/upload',
              data: {'id': id, 'fileName': displayFileName},
            );
            return;
          }
        }

        // The file belongs to its attachment: the tray shows it, and a send that
        // took it reads it, until that is sent or taken out, which deletes it.
        // The row stays to clean it up after a restart.
        if (entry?.status == QueuedAttachmentStatus.completed &&
            (_currentAttachment(filePath) != null || _sentHolds(filePath))) {
          _trayHeldRows[filePath] = (queue: uploader, id: id);
          return;
        }

        final sourceCleaned = await _cleanupAttachmentForGeneration(
          targetPath: filePath,
          ownershipPath: filePath,
          inflight: inflight,
          fencePathIdentity: true,
        );
        if (!sourceCleaned) {
          DebugLogger.warning(
            'terminal-upload-cleanup-deferred',
            scope: 'media/upload',
            data: {'id': id, 'fileName': displayFileName},
          );
          return;
        }

        await uploader.acknowledgeTerminal(id);
      }();
    }

    void finalizeTerminalOwnershipDetached(QueuedAttachment terminalEntry) {
      unawaited(() async {
        try {
          await finalizeTerminalOwnership(terminalEntry: terminalEntry);
        } catch (error, stackTrace) {
          DebugLogger.error(
            'terminal-upload-cleanup-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id, 'fileName': displayFileName},
          );
        } finally {
          if (!completer.isCompleted) completer.complete();
        }
      }());
    }

    late final StreamSubscription<List<QueuedAttachment>> sub;

    void reflectQueueSnapshot(List<QueuedAttachment> items) {
      final entry = items.where((e) => e.id == id).firstOrNull;
      if (entry == null) return;

      if (entry.status.isTerminal) {
        // Close the retry/join window before terminal composer publication.
        inflight.markNonJoinable();
      }

      try {
        final existing = _ownedAttachment(filePath, inflight);
        if (existing != null) {
          final status = switch (entry.status) {
            QueuedAttachmentStatus.pending ||
            QueuedAttachmentStatus.uploading => FileUploadStatus.uploading,
            QueuedAttachmentStatus.completed => FileUploadStatus.completed,
            QueuedAttachmentStatus.failed => FileUploadStatus.failed,
            QueuedAttachmentStatus.cancelled => FileUploadStatus.failed,
          };

          if (status == FileUploadStatus.completed && entry.fileId != null) {
            unawaited(
              _syncUploadedFile(
                entry.fileId!,
                api: uploadApi,
                ownership: fileCacheOwnership,
              ),
            );
          }

          final newState = FileUploadState(
            file: File(filePath),
            fileName: status == FileUploadStatus.failed
                ? source.name
                : displayFileName,
            fileSize: status == FileUploadStatus.failed
                ? source.size
                : queuedFileSize,
            progress: status == FileUploadStatus.completed
                ? 1.0
                : existing.progress,
            status: status,
            fileId: entry.fileId ?? existing.fileId,
            error: entry.lastError,
            refusedForGood: uploader.wasRefused(id),
            serverReason: uploader.serverReason(id),
            isImage: isImage,
          );
          _updateAttachmentIfOwned(filePath, inflight, newState);
        }
      } catch (error, stackTrace) {
        DebugLogger.error(
          'file-upload-state-update-failed',
          scope: 'media/upload',
          error: error,
          stackTrace: stackTrace,
          data: {'id': id},
        );
      }

      switch (entry.status) {
        case QueuedAttachmentStatus.completed:
        case QueuedAttachmentStatus.cancelled:
          unawaited(sub.cancel());
          finalizeTerminalOwnershipDetached(entry);
          break;
        case QueuedAttachmentStatus.failed:
          // Failed rows are explicitly retryable. Keep their source and Drift
          // row intact; only settle this execution/listener so a later retry
          // can start a fresh controller generation.
          unawaited(sub.cancel());
          if (!completer.isCompleted) completer.complete();
          break;
        default:
          break;
      }
    }

    sub = uploader.queueStream.listen(
      reflectQueueSnapshot,
      onDone: () {
        // The queue was disposed (server switch / logout) before this upload
        // reached a terminal status. Resolve the awaiting caller so it does not
        // hang; the item stays in the previous server's Drift table and resumes
        // when that server is next active, if a message holds it still. Do not clean converted temp files
        // here: the kept row still points at the file, which must survive for
        // the resume to succeed. (An interrupted-and-never-resumed upload leaks
        // the temp dir until OS cleanup — preferable to losing the attachment.)
        if (!completer.isCompleted) completer.complete();
      },
    );

    // Wire the cancel path before publishing the attachment so every visible
    // queued item already has terminal and explicit-cancel ownership.
    await inflight.installCancelHandler(() async {
      try {
        final cancellationPersisted = await uploader.cancel(id);
        await sub.cancel();
        if (!cancellationPersisted) {
          DebugLogger.warning(
            'cancelled-upload-persistence-deferred',
            scope: 'media/upload',
            data: {'id': id, 'fileName': displayFileName},
          );
          return;
        }
        final cancelledEntry = uploader.queue
            .where((entry) => entry.id == id)
            .firstOrNull;
        await finalizeTerminalOwnership(terminalEntry: cancelledEntry);
      } finally {
        // Cancellation/finalization errors still propagate to the explicit
        // caller, but the upload execution must settle so its generation and
        // controller resources cannot remain retained forever.
        if (!completer.isCompleted) completer.complete();
      }
    });
    if (!_isOperationActive(filePath, inflight)) {
      try {
        await inflight.cancel();
      } finally {
        // A cancellation already handled by the acquisition-phase handler has
        // no queue-stream terminal event to settle this later completer.
        if (!completer.isCompleted) completer.complete();
      }
      throw const MediaUploadCancelledException();
    }

    // Publishing here transfers UI/staging ownership only after the durable
    // row exists and its terminal listener is installed. Local direct/Hermes
    // routes publish earlier through [onLocalOwnershipAcquired] because their
    // preparation updates the attachment in place.
    try {
      _throwIfOperationNotActive(filePath, inflight);
      onQueueOwnershipAcquired?.call(inflight);
      _captureCurrentAttachment(filePath, inflight);
      _throwIfOperationNotActive(filePath, inflight);
    } catch (error, stackTrace) {
      // The durable row and its lifecycle listener already own the source.
      // A provider teardown or synchronous publication failure must not make
      // the caller reclaim/delete a file that the queue will still consume.
      DebugLogger.error(
        'queued-upload-publication-failed',
        scope: 'media/upload',
        error: error,
        stackTrace: stackTrace,
        data: {'id': id, 'fileName': displayFileName},
      );
    }

    // The queue stream is broadcast and does not replay. A fast upload can
    // become terminal between enqueue() and listener registration, so reflect
    // the queue's retained snapshot once after the subscription is installed.
    reflectQueueSnapshot(uploader.queue);

    // enqueue() has persisted the queue row and this controller has installed
    // its terminal/cancellation ownership before the caller is acknowledged.
    try {
      _throwIfOperationNotActive(filePath, inflight);
      inflight.markAccepted();
    } finally {
      if (insertedQueueRow) uploader.releaseOwnerHold(id);
    }
    await completer.future;
  }

  Future<void> _syncUploadedFile(
    String fileId, {
    required ApiService? api,
    required OpenWebUiCacheOwnershipSnapshot? ownership,
  }) async {
    if (api == null || ownership == null) return;
    try {
      final raw = await api.getFileInfo(fileId);
      if (!openWebUiCacheOwnershipIsCurrent(_ref, ownership)) return;
      final file = FileInfo.fromJson(raw);
      if (!openWebUiCacheOwnershipIsCurrent(_ref, ownership)) return;
      _ref.read(userFilesProvider.notifier).upsert(file);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'upload-sync-failed',
        scope: 'files',
        error: error,
        stackTrace: stackTrace,
        data: {'fileId': fileId},
      );
    }
  }
}
