import 'package:conduit_core/services/file_refusal.dart';

/// What the phone says for each refusal of the core's verdict on a Direct
/// model's file (`DirectAttachmentRefusal`, by name).
const directRefusalReasons = {
  'unsupportedDocument': FileRefusalReason.fileUnsupported,
  'noImages': FileRefusalReason.modelReadsNoImages,
  'tooManyDocuments': FileRefusalReason.tooManyFiles,
  'documentTooLarge': FileRefusalReason.fileTooLarge,
  'pdfsTooLarge': FileRefusalReason.tooLargeTogether,
  'imagesTooLarge': FileRefusalReason.tooLargeTogether,
  'tooManyImages': FileRefusalReason.tooManyImages,
};
