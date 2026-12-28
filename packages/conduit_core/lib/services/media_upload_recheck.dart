part of 'media_upload.dart';

/// Whether [error] is about the model the file was for, never about the file
/// itself: another model of the same place may take it.
bool _isAboutModel(Object error) => switch (error) {
  FileRefusalException(:final refusal) => switch (refusal.reason) {
    FileRefusalReason.imagesNotTaken ||
    FileRefusalReason.modelReadsNoImages ||
    FileRefusalReason.pdfNotTaken ||
    FileRefusalReason.fileUnsupported ||
    FileRefusalReason.attachedForAnotherModel => true,
    _ => false,
  },
  DirectChatInputException(message: kDirectModelUnavailableMessage) => true,
  _ => false,
};

extension _RefusedFiles on MediaUploadCoordinator {
  /// Checks the refused files again once what changed the model is done: the
  /// message box may change with it.
  void _recheckSoon() {
    if (_recheckScheduled) return;
    _recheckScheduled = true;
    scheduleMicrotask(() {
      _recheckScheduled = false;
      if (_ref.mounted) _recheckRefusedFiles();
    });
  }

  /// Tries each file of the message box that a model refused again, once
  /// another is chosen: it is read where it was attached for, or refused as
  /// attached for another model. One that is uploaded waits for Retry.
  void _recheckRefusedFiles() {
    final model = _ref.read(selectedModelProvider)?.id;
    if (model == null) return;
    for (final file in _ref.read(attachedFilesProvider)) {
      final refusedBy = _refusedBy[file];
      if (refusedBy == null || refusedBy == model) continue;
      if (file.attachedFor == null || file.retriesUpload) continue;
      _retryInTray(file).ignore();
    }
  }
}
