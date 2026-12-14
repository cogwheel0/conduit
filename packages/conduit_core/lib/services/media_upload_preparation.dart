part of 'media_upload.dart';

extension _AttachmentPreparation on MediaUploadCoordinator {
  Future<void> _prepareDirectAttachment({
    required String filePath,
    required String fileName,
    required bool isImage,
    required bool selectedModelSupportsImages,
    required bool selectedModelSupportsOpenRouterPdf,
    required int maxImages,
    required UploadAttempt inflight,
  }) async {
    if (!isImage) {
      final isOpenRouterPdf =
          selectedModelSupportsOpenRouterPdf &&
          isDirectOpenRouterPdfFileNameSupported(fileName);
      if (!isOpenRouterPdf &&
          !isDirectLocalDocumentFileNameSupported(fileName)) {
        throw const DirectChatInputException(
          'Direct chats support local UTF-8 text and DOCX documents.',
        );
      }
      final attachments = _ref.read(attachedFilesProvider);
      final documentPaths = <String>{
        for (final attachment in attachments)
          if (attachment.isImage != true &&
              attachment.status != FileUploadStatus.failed)
            attachment.file.path,
        filePath,
      };
      if (documentPaths.length > kDirectMaxLocalDocuments) {
        throw const DirectChatInputException(
          'Direct chats support up to 4 local documents per message.',
        );
      }
      final file = File(filePath);
      final stat = await file.stat();
      _throwIfOperationNotActive(filePath, inflight);
      if (stat.size > kDirectMaxLocalDocumentBytes) {
        throw const DirectChatInputException(
          'This document exceeds the Direct local-document size limit.',
        );
      }
      if (isOpenRouterPdf) {
        final pdfBytesByPath = <String, int>{
          for (final attachment in attachments)
            if (attachment.isImage != true &&
                attachment.status != FileUploadStatus.failed &&
                isDirectOpenRouterPdfFileNameSupported(attachment.fileName))
              attachment.file.path: attachment.fileSize,
          filePath: stat.size,
        };
        var aggregatePdfBytes = 0;
        for (final bytes in pdfBytesByPath.values) {
          aggregatePdfBytes += bytes;
          _throwIfOperationNotActive(filePath, inflight);
          if (aggregatePdfBytes > _kDirectMaxAggregatePdfBytes) {
            throw const DirectChatInputException(
              'The attached PDFs exceed the Direct attachment size limit.',
            );
          }
        }
      }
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

    if (!selectedModelSupportsImages) {
      throw const DirectChatInputException(
        'This direct model does not support image attachments.',
      );
    }

    final attachments = _ref.read(attachedFilesProvider);
    final imagesByPath = <String, FileUploadState>{
      for (final attachment in attachments)
        if (attachment.isImage == true &&
            attachment.status != FileUploadStatus.failed)
          attachment.file.path: attachment,
    };
    final imagePaths = <String>{...imagesByPath.keys, filePath};
    if (imagePaths.length > maxImages) {
      throw DirectChatInputException(
        'Direct chats support up to $maxImages '
        '${maxImages == 1 ? 'image' : 'images'} per message.',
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
          ? decodedImageByteLength(
              preparedDataUrl,
              maxDecodedBytes: kDirectMaxDecodedImageBytes - settledImageBytes,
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
      if (settledImageBytes > kDirectMaxDecodedImageBytes) {
        throw const DirectChatInputException(
          'Direct chat images must be 20 MB or less in total.',
        );
      }
    }
    final inline = await _inlineImageSource(
      filePath,
      fileName: fileName,
      limit: kDirectMaxDecodedImageBytes,
      settledBytes: settledImageBytes,
      shrinkable: shrinkable,
      inflight: inflight,
    );
    if (inline == null) {
      throw const DirectChatInputException(
        'Direct chat images must be 20 MB or less in total.',
      );
    }
    final (path: source, otherBytes: otherImageBytes) = inline;

    final String? dataUrl;
    try {
      dataUrl = await _encodeImage(File(source));
    } finally {
      if (source != filePath) await cleanupTerminalAttachmentFile(source);
    }
    _throwIfOperationNotActive(filePath, inflight);
    if (dataUrl == null) {
      throw const DirectChatInputException(
        'The selected image could not be prepared for this direct model.',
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
      if (length > await _libreChatServerFileSizeLimit(api)) {
        throw const LibreChatApiException(
          message: 'This file is larger than the LibreChat server accepts.',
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
      inflight.abortRequest = () {
        if (!cancelToken.isCancelled) cancelToken.cancel('removed');
      };
      if (inflight.isCancelled) inflight.abortRequest!();
      final record = await api.uploadFile(
        bytes: bytes,
        filename: uploadName,
        fileId: fileId,
        endpoint: target.endpoint,
        endpointType: target.endpointType,
        mimeType: uploadMime,
        imageSize: size,
        agentId: target.agentId,
        onProgress: (sent, total) {
          if (total > 0 && _isOperationActive(filePath, inflight)) {
            progress((sent / total).clamp(0, 0.99).toDouble());
          }
        },
        cancelToken: cancelToken,
      );
      _throwIfOperationNotActive(filePath, inflight);
      // The record is the uploading account's; another account in use
      // never gets it.
      _throwIfLibreChatAccountChanged(accountId);
      final serverId = record['file_id'] is String
          ? record['file_id'] as String
          : fileId;
      _ref.read(libreChatUploadedFilesProvider.notifier).record({
        ...record,
        'file_id': serverId,
      });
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

  Future<void> _prepareHermesAttachment({
    required String filePath,
    required String fileName,
    required bool isImage,
    required UploadAttempt inflight,
  }) async {
    final attachments = _ref.read(attachedFilesProvider);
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
              ? "Hermes can't read PDF attachments over this connection. "
                    'Attach text or DOCX files instead.'
              : 'Hermes supports local UTF-8 text and DOCX documents.',
        );
      }
      final documentPaths = <String>{
        for (final attachment in activeAttachments)
          if (attachment.isImage != true) attachment.file.path,
        filePath,
      };
      if (documentPaths.length >
          (desktop ? kHermesMaxLocalDocuments : kHermesApiServerMaxDocuments)) {
        throw HermesChatInputException(
          desktop
              ? kHermesTooManyFilesMessage
              : kHermesApiServerTooManyFilesMessage,
        );
      }
      final file = File(filePath);
      final stat = await file.stat();
      _throwIfOperationNotActive(filePath, inflight);
      if (stat.size >
          (desktop
              ? kHermesMaxLocalDocumentBytes
              : kHermesApiServerMaxDocumentBytes)) {
        throw HermesChatInputException(
          desktop
              ? kHermesFilesTooLargeMessage
              : 'This document exceeds the Hermes local-document size limit.',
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
        'This Hermes server does not advertise image input support.',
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
    final tooManyImages = desktop
        ? kHermesTooManyImagesMessage
        : kHermesApiServerTooManyImagesMessage;
    final tooLarge = desktop
        ? kHermesImageTooLargeMessage
        : kHermesApiServerImagesTooLargeMessage;

    final imagesByPath = <String, FileUploadState>{
      for (final attachment in activeAttachments)
        if (attachment.isImage == true) attachment.file.path: attachment,
    };
    final imagePaths = <String>{...imagesByPath.keys, filePath};
    if (imagePaths.length > maxImages) {
      throw HermesChatInputException(tooManyImages);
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
      final int bytes;
      try {
        bytes = preparedDataUrl != null
            ? decodedImageByteLength(
                preparedDataUrl,
                maxDecodedBytes: maxTotal - settledImageBytes,
              )
            : await File(path).length();
      } on DirectChatInputException catch (error) {
        throw HermesChatInputException(error.message);
      }
      _throwIfOperationNotActive(filePath, inflight);
      if (preparedDataUrl == null &&
          attachment != null &&
          convertsImageToFit(attachment.fileName)) {
        shrinkable.add((path: path, bytes: bytes));
        continue;
      }
      settledImageBytes += bytes;
      if (settledImageBytes > maxTotal) {
        throw HermesChatInputException(tooLarge);
      }
    }
    final inline = await _inlineImageSource(
      filePath,
      fileName: fileName,
      limit: maxTotal,
      perImage: maxEach,
      settledBytes: settledImageBytes,
      shrinkable: shrinkable,
      inflight: inflight,
    );
    if (inline == null) {
      throw HermesChatInputException(tooLarge);
    }
    final (path: source, otherBytes: otherImageBytes) = inline;

    final String? dataUrl;
    try {
      dataUrl = await _encodeImage(File(source));
    } finally {
      if (source != filePath) await cleanupTerminalAttachmentFile(source);
    }
    _throwIfOperationNotActive(filePath, inflight);
    if (dataUrl == null) {
      throw const HermesChatInputException(
        'The selected image could not be prepared for Hermes.',
      );
    }
    final int decodedBytes;
    try {
      decodedBytes = decodedImageByteLength(
        dataUrl,
        maxDecodedBytes: math.min(maxEach, maxTotal - otherImageBytes),
        tooLargeMessage: tooLarge,
      );
    } on DirectChatInputException catch (error) {
      throw HermesChatInputException(error.message);
    }
    if (otherImageBytes + decodedBytes > maxTotal) {
      throw HermesChatInputException(tooLarge);
    }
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

  void _throwIfHermesFilesRefusedHere() {
    if (!hermesFilesAllowedInChat(_ref.read(activeConversationProvider)?.id)) {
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
  /// and what the message's other images count beside it; null when it does
  /// not fit in [limit]. Hermes and Direct measure an image before encoding
  /// it, and a PNG is kept as picked, so a large screenshot meets their limit
  /// here.
  ///
  /// The others count [settledBytes], and each of [shrinkable], not
  /// prepared yet, its file. The image goes as it is when it fits beside
  /// them, else as a JPEG of it when [convertsImageToFit] allows one and that
  /// fits. When neither fits, each of [shrinkable] counts as the smaller of
  /// its file and a JPEG of it, which its own preparation will choose in
  /// turn, and this image goes as the smaller of its own two if that fits.
  /// The caller removes a JPEG made here once it is encoded.
  Future<({String path, int otherBytes})?> _inlineImageSource(
    String filePath, {
    required String fileName,
    required int limit,
    required int settledBytes,
    required List<({String path, int bytes})> shrinkable,
    required UploadAttempt inflight,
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
      return null;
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
