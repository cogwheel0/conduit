part of 'media_upload.dart';

extension _AttachmentPreparation on MediaUploadCoordinator {
  Future<void> _prepareDirectAttachment({
    required String filePath,
    required String fileName,
    required bool isImage,
    required DirectAttachmentLimits limits,
    required UploadAttempt inflight,
  }) async {
    final shownName = directShownFileName(fileName);
    final file = File(filePath);
    final stat = isImage ? null : await file.stat();
    _throwIfOperationNotActive(filePath, inflight);
    final others = <String, FileUploadState>{
      for (final attachment in _box.boxOf(inflight.attachmentOwner))
        if (attachment.file.path != filePath &&
            attachment.status != FileUploadStatus.failed)
          attachment.file.path: attachment,
    };
    // Pictures are weighed below, once each is known to need shrinking or not.
    final verdict = directFileVerdict(
      name: fileName,
      bytes: stat?.size ?? 0,
      isImage: isImage,
      limits: limits,
      others: [
        for (final other in others.values)
          DirectTrayFile(
            name: other.fileName,
            isImage: other.isImage == true,
            bytes: other.isImage == true ? 0 : other.fileSize,
          ),
      ],
    );
    if (verdict.refusal case final refusal?) {
      throw DirectFileRefusedException(
        _directRefusal(refusal, verdict.limit, shownName),
      );
    }
    if (stat != null) {
      final isOpenRouterPdf = verdict.kind == DirectFileKind.openRouterPdf;
      final opaqueId = _localDocumentOpaqueId(file, stat);
      _updatePreparedDirectState(
        filePath: filePath,
        fileName: fileName,
        fileSize: stat.size,
        fileId:
            '${isOpenRouterPdf ? kDirectOpenRouterPdfAttachmentPrefix : kDirectLocalDocumentAttachmentPrefix}$opaqueId',
        isImage: false,
        inflight: inflight,
      );
      return;
    }

    var settledImageBytes = 0;
    final shrinkable = <({String path, int bytes})>[];
    final images = {
      for (final MapEntry(key: path, value: other) in others.entries)
        if (other.isImage == true) path: other,
    };
    for (final MapEntry(key: path, value: attachment) in images.entries) {
      final preparedDataUrl =
          attachment.base64DataUrl ??
          ((attachment.fileId?.startsWith('data:image/') ?? false)
              ? attachment.fileId
              : null);
      final bytes = preparedDataUrl != null
          ? decodedImageByteLength(preparedDataUrl)
          : await File(path).length();
      _throwIfOperationNotActive(filePath, inflight);
      if (preparedDataUrl == null && convertsImageToFit(attachment.fileName)) {
        shrinkable.add((path: path, bytes: bytes));
        continue;
      }
      settledImageBytes += bytes;
      if (settledImageBytes > kDirectMaxDecodedImageBytes) {
        throw _directImagesTooLarge(null);
      }
    }
    final inline = await _inlineImageSource(
      filePath,
      fileName: fileName,
      limit: kDirectMaxDecodedImageBytes,
      settledBytes: settledImageBytes,
      shrinkable: shrinkable,
      inflight: inflight,
      tooLarge: (byItself) =>
          _directImagesTooLarge(byItself ? shownName : null),
    );
    final (path: source, otherBytes: otherImageBytes) = inline;

    final String? dataUrl;
    try {
      dataUrl = await _encodeImage(File(source));
    } finally {
      if (source != filePath) await cleanupTerminalAttachmentFile(source);
    }
    _throwIfOperationNotActive(filePath, inflight);
    if (dataUrl == null) {
      throw DirectFileRefusedException(
        FileRefusal(FileRefusalReason.fileUnreadable, name: shownName),
      );
    }
    final decodedBytes = validatePreparedDirectImageDataUrl(
      dataUrl,
      otherImageBytes: otherImageBytes,
    );

    final existing = _ownedAttachment(filePath, inflight);
    if (existing != null) {
      _updatePreparedDirectState(
        filePath: filePath,
        fileName: existing.fileName,
        fileSize: decodedBytes,
        fileId: dataUrl,
        isImage: true,
        base64DataUrl: dataUrl,
        inflight: inflight,
      );
    }
    // Keep the local staging file composer-owned until removal/clear. Eager
    // deletion from this async continuation cannot be made atomic with a user
    // cancelling and re-staging different bytes at the exact same pathname.
  }

  FileRefusal _directRefusal(
    DirectAttachmentRefusal refusal,
    int? limit,
    String? name,
  ) => switch (refusal) {
    DirectAttachmentRefusal.unsupportedDocument => FileRefusal(
      FileRefusalReason.fileUnsupported,
      name: name,
    ),
    DirectAttachmentRefusal.tooManyDocuments => FileRefusal(
      FileRefusalReason.tooManyFiles,
      limit: limit,
    ),
    DirectAttachmentRefusal.documentTooLarge => FileRefusal.over(
      FileRefusalReason.fileTooLarge,
      limit!,
      name: name,
    ),
    DirectAttachmentRefusal.pdfsTooLarge ||
    DirectAttachmentRefusal.imagesTooLarge => FileRefusal.over(
      FileRefusalReason.tooLargeTogether,
      limit!,
    ),
    DirectAttachmentRefusal.noImages => const FileRefusal(
      FileRefusalReason.modelReadsNoImages,
    ),
    DirectAttachmentRefusal.tooManyImages => FileRefusal(
      FileRefusalReason.tooManyImages,
      limit: limit,
    ),
  };

  void _updatePreparedDirectState({
    required String filePath,
    required String fileName,
    required int fileSize,
    required String fileId,
    required bool isImage,
    required UploadAttempt inflight,
    String? base64DataUrl,
  }) {
    final existing = _ownedAttachment(filePath, inflight);
    if (existing == null) return;
    _updateAttachmentIfOwned(
      filePath,
      inflight,
      FileUploadState(
        file: existing.file,
        fileName: fileName,
        fileSize: fileSize,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: fileId,
        isImage: isImage,
        base64DataUrl: base64DataUrl,
      ),
    );
  }

  /// The largest file the LibreChat server takes: its `serverFileSizeLimit`
  /// setting, in megabytes, else LibreChat's own 512 MB.
  Future<int> _libreChatServerFileSizeLimit(LibreChatApiService api) async {
    const megabyte = 1024 * 1024;
    try {
      final limit = (await api.fileConfig())['serverFileSizeLimit'];
      if (limit is num && limit >= 0) return (limit * megabyte).floor();
    } catch (_) {
      // A server that cannot say keeps LibreChat's default.
    }
    return 512 * megabyte;
  }

  void _throwIfLibreChatAccountChanged(String? accountId) {
    if (_ref.read(activeLibreChatAccountProvider)?.id != accountId) {
      throw const LibreChatApiException(
        message: 'The LibreChat account changed while preparing this file.',
      );
    }
  }

  /// Uploads an attachment to the LibreChat server of [model], which keeps
  /// it for the turn that names it. Images go up with their size, converted
  /// to JPEG first when LibreChat could not read their format.
  Future<void> _uploadLibreChatAttachment({
    required String filePath,
    required String fileName,
    required String? mimeType,
    required bool isImage,
    required Model model,
    required String? accountId,
    required UploadAttempt inflight,
  }) async {
    final api = _ref.read(libreChatApiServiceProvider);
    final target = libreChatTargetOf(model);
    if (api == null || target == null) {
      throw const LibreChatApiException(message: 'LibreChat is not signed in.');
    }
    var uploadPath = filePath;
    var uploadName = fileName;
    var uploadMime = mimeType ?? _libreChatMimeType(fileName);
    String? convertedPath;
    if (isImage &&
        !await _isPickedConversion(filePath) &&
        convertsImageForUpload(fileName, await File(filePath).length())) {
      convertedPath = await _convertImage(filePath);
      if (convertedPath != null &&
          !await _keepsConversion(fileName, filePath, convertedPath)) {
        await cleanupTerminalAttachmentFile(convertedPath);
        convertedPath = null;
      }
      if (convertedPath != null) {
        uploadPath = convertedPath;
        final dot = fileName.lastIndexOf('.');
        uploadName = '${dot > 0 ? fileName.substring(0, dot) : fileName}.jpg';
        uploadMime = 'image/jpeg';
      }
    }
    try {
      // A file larger than the server takes is refused before it is read
      // into memory to go up.
      final length = await File(uploadPath).length();
      final limit = await _libreChatServerFileSizeLimit(api);
      if (length > limit) {
        throw FileTooLargeForServerException(
          FileRefusal.over(
            FileRefusalReason.fileTooLarge,
            limit,
            name: fileName,
          ),
        );
      }
      final bytes = await File(uploadPath).readAsBytes();
      _throwIfOperationNotActive(filePath, inflight);
      final size = isImage ? await _imageSize(bytes) : null;
      final owned = _ownedAttachment(filePath, inflight);
      void progress(double value) {
        if (owned == null) return;
        _updateAttachmentIfOwned(
          filePath,
          inflight,
          FileUploadState(
            file: owned.file,
            // The source's name: the attachment still points at the source,
            // so a retry converts it again.
            fileName: fileName,
            fileSize: bytes.length,
            progress: value,
            status: FileUploadStatus.uploading,
            isImage: isImage,
          ),
        );
      }

      progress(0);
      final fileId = const Uuid().v4();
      // Removing the attachment stops its request, so the next file is not
      // held behind it.
      final cancelToken = CancelToken();
      var sentWhole = false;
      final answered = api.uploadFile(
        bytes: bytes,
        filename: uploadName,
        fileId: fileId,
        endpoint: target.endpoint,
        endpointType: target.endpointType,
        mimeType: uploadMime,
        imageSize: size,
        agentId: target.agentId,
        onProgress: (sent, total) {
          if (total > 0) sentWhole = sent >= total;
          if (total > 0 && _isOperationActive(filePath, inflight)) {
            progress((sent / total).clamp(0, 0.99).toDouble());
          }
        },
        cancelToken: cancelToken,
      );
      final leftBehind = Completer<Never>();
      inflight.abortRequest = () {
        if (sentWhole && inflight.givenUp) {
          // The server may keep it by now: its answer says what to delete, and
          // nothing here waits for that.
          answered.then(
            (record) => _deleteGivenUpUpload(record, accountId),
            onError: (Object _) {},
          );
          if (!leftBehind.isCompleted) {
            leftBehind.completeError(const MediaUploadCancelledException());
          }
        } else if (!cancelToken.isCancelled) {
          cancelToken.cancel('removed');
        }
      };
      if (inflight.isCancelled) inflight.abortRequest!();
      final record = await Future.any([answered, leftBehind.future]);
      inflight.abortRequest = null;
      _throwIfOperationNotActive(filePath, inflight);
      // The record is the uploading account's; another account in use
      // never gets it.
      _throwIfLibreChatAccountChanged(accountId);
      final givenId = record['file_id'];
      final serverId = givenId is String ? givenId : fileId;
      final uploads = _ref.read(libreChatUploadedFilesProvider.notifier);
      givenId is String
          ? uploads.recordUpload(record)
          : uploads.record({...record, 'file_id': serverId});
      _updatePreparedState(
        filePath: filePath,
        fileName: uploadName,
        fileSize: bytes.length,
        fileId: serverId,
        isImage: isImage,
        inflight: inflight,
        forHermes: false,
      );
    } finally {
      if (convertedPath != null) {
        await cleanupTerminalAttachmentFile(convertedPath);
      }
    }
  }

  void _deleteGivenUpUpload(Map<String, dynamic> record, String? accountId) {
    // Another file can be attached from the same path by now: it has an id of
    // its own.
    if (!_ref.mounted ||
        record['file_id'] is! String ||
        _heldFileIds.contains(record['file_id'])) {
      return;
    }
    unawaited(
      _ref
          .read(libreChatUnsentFilesProvider)
          .deleteUpload(record, account: accountId),
    );
  }

  Future<void> _prepareHermesAttachment({
    required String filePath,
    required String fileName,
    required bool isImage,
    required UploadAttempt inflight,
  }) async {
    final shownName = sanitizeHermesDocumentFilename(fileName);
    final attachments = _box.boxOf(inflight.attachmentOwner);
    final activeAttachments = attachments
        .where((attachment) => attachment.status != FileUploadStatus.failed)
        .toList(growable: false);

    if (!isImage) {
      final desktop =
          _ref.read(hermesConfigProvider).mode ==
          HermesBackendMode.desktopGateway;
      final responsesPdf =
          !desktop &&
          hermesCapabilitiesNow(_ref).inputFiles &&
          isHermesResponsesPdfFileNameSupported(fileName);
      if (!desktop &&
          !responsesPdf &&
          !isHermesLocalDocumentFileNameSupported(fileName)) {
        throw HermesChatInputException(
          isHermesResponsesPdfFileNameSupported(fileName)
              ? const FileRefusal(FileRefusalReason.pdfNotTaken)
              : FileRefusal(FileRefusalReason.fileUnsupported, name: shownName),
        );
      }
      final documentPaths = <String>{
        for (final attachment in activeAttachments)
          if (attachment.isImage != true) attachment.file.path,
        filePath,
      };
      final maxFiles = desktop
          ? kHermesMaxLocalDocuments
          : kHermesApiServerMaxDocuments;
      if (documentPaths.length > maxFiles) {
        throw HermesChatInputException(
          FileRefusal(FileRefusalReason.tooManyFiles, limit: maxFiles),
        );
      }
      final file = File(filePath);
      final stat = await file.stat();
      _throwIfOperationNotActive(filePath, inflight);
      final maxBytes = desktop
          ? kHermesMaxLocalDocumentBytes
          : kHermesApiServerMaxDocumentBytes;
      if (stat.size > maxBytes) {
        throw HermesChatInputException(
          FileRefusal.over(
            FileRefusalReason.fileTooLarge,
            maxBytes,
            name: shownName,
          ),
        );
      }
      final opaqueId = _localDocumentOpaqueId(file, stat);
      _updatePreparedState(
        filePath: filePath,
        fileName: fileName,
        fileSize: stat.size,
        fileId: '$kHermesLocalDocumentIdPrefix$opaqueId',
        isImage: false,
        inflight: inflight,
        forHermes: true,
      );
      return;
    }

    final capabilities = hermesCapabilitiesNow(_ref);
    if (!capabilities.inputImages) {
      throw const HermesChatInputException(
        FileRefusal(FileRefusalReason.imagesNotTaken),
      );
    }

    // A Desktop Gateway takes Hermes Desktop's limits, each image on its
    // own; the API server a budget its request body can carry.
    final desktop =
        _ref.read(hermesConfigProvider).mode ==
        HermesBackendMode.desktopGateway;
    final maxImages = desktop
        ? kHermesMaxInlineImages
        : kHermesApiServerMaxImages;
    final maxTotal = desktop
        ? kHermesMaxDecodedImageBytes
        : kHermesApiServerMaxImageBytes;
    final maxEach = desktop ? kHermesMaxAttachmentBytes : maxTotal;
    final imagesByPath = <String, FileUploadState>{
      for (final attachment in activeAttachments)
        if (attachment.isImage == true) attachment.file.path: attachment,
    };
    final imagePaths = <String>{...imagesByPath.keys, filePath};
    if (imagePaths.length > maxImages) {
      throw HermesChatInputException(
        FileRefusal(FileRefusalReason.tooManyImages, limit: maxImages),
      );
    }

    var settledImageBytes = 0;
    final shrinkable = <({String path, int bytes})>[];
    for (final path in imagePaths) {
      if (path == filePath) continue;
      final attachment = imagesByPath[path];
      final preparedDataUrl =
          attachment?.base64DataUrl ??
          ((attachment?.fileId?.startsWith('data:image/') ?? false)
              ? attachment!.fileId
              : null);
      final bytes = preparedDataUrl != null
          ? hermesImageByteLength(
              preparedDataUrl,
              name: attachment?.fileName,
              maxBytes: maxTotal,
              otherBytes: settledImageBytes,
            )
          : await File(path).length();
      _throwIfOperationNotActive(filePath, inflight);
      if (preparedDataUrl == null &&
          attachment != null &&
          convertsImageToFit(attachment.fileName)) {
        shrinkable.add((path: path, bytes: bytes));
        continue;
      }
      settledImageBytes += bytes;
      if (settledImageBytes > maxTotal) throw hermesImagesTooLarge(maxTotal);
    }
    final inline = await _inlineImageSource(
      filePath,
      fileName: fileName,
      limit: maxTotal,
      perImage: maxEach,
      settledBytes: settledImageBytes,
      shrinkable: shrinkable,
      inflight: inflight,
      tooLarge: (byItself) => byItself
          ? hermesImagesTooLarge(maxEach, name: fileName)
          : hermesImagesTooLarge(maxTotal),
    );
    final (path: source, otherBytes: otherImageBytes) = inline;

    final String? dataUrl;
    try {
      dataUrl = await _encodeImage(File(source));
    } finally {
      if (source != filePath) await cleanupTerminalAttachmentFile(source);
    }
    _throwIfOperationNotActive(filePath, inflight);
    if (dataUrl == null) {
      throw HermesChatInputException(
        FileRefusal(FileRefusalReason.fileUnreadable, name: shownName),
      );
    }
    final decodedBytes = hermesImageByteLength(
      dataUrl,
      name: fileName,
      maxBytes: maxEach,
      maxTotalBytes: maxTotal,
      otherBytes: otherImageBytes,
    );
    _updatePreparedState(
      filePath: filePath,
      fileName: fileName,
      fileSize: decodedBytes,
      fileId: dataUrl,
      isImage: true,
      base64DataUrl: dataUrl,
      inflight: inflight,
      forHermes: true,
    );
    // Composer removal owns cleanup; a cancelled encoder must never delete a
    // newly re-staged image that happens to reuse the same pathname.
  }

  void _throwIfHermesFilesRefusedIn(Conversation? chat, UploadAttempt inflight) {
    final now = _box.isAside(inflight.attachmentOwner)
        ? chat
        : _ref.read(activeConversationProvider);
    if (!hermesFilesAllowedInChat(now?.id)) {
      throw const HermesFilesRefusedException(HermesFilesRefusal.notItsOwnChat);
    }
  }

  /// A Hermes or LibreChat file made ready for the next message. Only one
  /// prepared [forHermes] is marked as Hermes's: it goes to Hermes or
  /// nowhere.
  void _updatePreparedState({
    required String filePath,
    required String fileName,
    required int fileSize,
    required String fileId,
    required bool isImage,
    required UploadAttempt inflight,
    required bool forHermes,
    String? base64DataUrl,
  }) {
    final existing = _ownedAttachment(filePath, inflight);
    if (existing == null) return;
    final prepared = FileUploadState(
      file: existing.file,
      fileName: fileName,
      fileSize: fileSize,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: fileId,
      isImage: isImage,
      base64DataUrl: base64DataUrl,
    );
    _updateAttachmentIfOwned(
      filePath,
      inflight,
      forHermes ? markHermesFile(prepared) : prepared,
    );
  }

  /// The file the image at [filePath], named [fileName], goes inline from,
  /// and what the message's other images count beside it. Throws [tooLarge]
  /// when it does not fit in [limit], told whether it is over by itself.
  /// Hermes and Direct measure an image before encoding it, and a PNG is kept
  /// as picked, so a large screenshot meets their limit here.
  ///
  /// The others count [settledBytes], and each of [shrinkable], not
  /// prepared yet, its file. The image goes as it is when it fits beside
  /// them, else as a JPEG of it when [convertsImageToFit] allows one and that
  /// fits. When neither fits, each of [shrinkable] counts as the smaller of
  /// its file and a JPEG of it, which its own preparation will choose in
  /// turn, and this image goes as the smaller of its own two if that fits.
  /// The caller removes a JPEG made here once it is encoded.
  Future<({String path, int otherBytes})> _inlineImageSource(
    String filePath, {
    required String fileName,
    required int limit,
    required int settledBytes,
    required List<({String path, int bytes})> shrinkable,
    required UploadAttempt inflight,
    required Exception Function(bool byItself) tooLarge,
    int? perImage,
  }) async {
    int room(int otherBytes) => math.min(limit - otherBytes, perImage ?? limit);
    final sourceBytes = await File(filePath).length();
    _throwIfOperationNotActive(filePath, inflight);
    var otherBytes = settledBytes;
    for (final other in shrinkable) {
      otherBytes += other.bytes;
    }
    if (sourceBytes <= room(otherBytes)) {
      return (path: filePath, otherBytes: otherBytes);
    }
    String? converted;
    int? convertedBytes;
    if (convertsImageToFit(fileName)) {
      converted = await _convertImage(filePath);
      if (converted == filePath) converted = null;
      if (converted != null) convertedBytes = await _fileBytes(converted);
    }
    if (shrinkable.isNotEmpty &&
        (convertedBytes == null || convertedBytes > room(otherBytes)) &&
        _isOperationActive(filePath, inflight)) {
      otherBytes = settledBytes;
      for (final other in shrinkable) {
        otherBytes += await _smallestImageBytes(other.path, other.bytes);
      }
    }
    final useConversion =
        convertedBytes != null && convertedBytes < sourceBytes;
    final bytes = useConversion ? convertedBytes : sourceBytes;
    if (bytes > room(otherBytes) || !_isOperationActive(filePath, inflight)) {
      if (converted != null) await cleanupTerminalAttachmentFile(converted);
      _throwIfOperationNotActive(filePath, inflight);
      throw tooLarge(bytes > room(0));
    }
    if (!useConversion && converted != null) {
      await cleanupTerminalAttachmentFile(converted);
    }
    return (
      path: useConversion ? converted! : filePath,
      otherBytes: otherBytes,
    );
  }

  /// The smaller of [bytes], the size of the image at [filePath], and a JPEG
  /// of it, which is removed once measured.
  Future<int> _smallestImageBytes(String filePath, int bytes) async {
    final String? converted;
    try {
      converted = await _convertImage(filePath);
    } catch (_) {
      return bytes;
    }
    if (converted == null || converted == filePath) return bytes;
    try {
      final convertedBytes = await _fileBytes(converted);
      return convertedBytes != null && convertedBytes < bytes
          ? convertedBytes
          : bytes;
    } finally {
      await cleanupTerminalAttachmentFile(converted);
    }
  }

  Future<int?> _fileBytes(String filePath) async {
    try {
      return await File(filePath).length();
    } on FileSystemException {
      return null;
    }
  }

  /// Whether [filePath] is the JPEG `compressPickedImage` made of a photo as
  /// it was picked. It went through [convertsImageForUpload] then, and is not
  /// encoded again.
  Future<bool> _isPickedConversion(String filePath) async =>
      await resolveConvertedUploadFile(filePath) != null;

  /// Whether the JPEG at [convertedPath] goes up in place of [filePath], an
  /// image named [fileName]. The name decides: a staged path need not keep
  /// the picked file's extension. A size that cannot be read keeps the JPEG.
  Future<bool> _keepsConversion(
    String fileName,
    String filePath,
    String convertedPath,
  ) async {
    try {
      return keepsConvertedImage(
        fileName,
        originalBytes: await File(filePath).length(),
        convertedBytes: await File(convertedPath).length(),
      );
    } on FileSystemException {
      return true;
    }
  }
}

/// The type LibreChat checks a file against, from its name.
String? _libreChatMimeType(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0) return null;
  return switch (fileName.substring(dot + 1).toLowerCase()) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'md' => 'text/markdown',
    'csv' => 'text/csv',
    'json' => 'application/json',
    'html' || 'htm' => 'text/html',
    'docx' =>
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xlsx' =>
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    _ => null,
  };
}
