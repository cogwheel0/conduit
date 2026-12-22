import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/services/file_refusal.dart';

/// What the user is told of [refusal], a file not taken for a message.
String fileRefusalText(AppLocalizations l10n, FileRefusal refusal) {
  final name = refusal.name ?? l10n.attachmentLabel;
  final limit = refusal.limit ?? 0;
  return switch (refusal.reason) {
    FileRefusalReason.imagesNotTaken => l10n.fileRefusalImagesNotTaken,
    FileRefusalReason.pdfNotTaken => l10n.fileRefusalPdfNotTaken,
    FileRefusalReason.tooManyImages => l10n.fileRefusalTooManyImages(limit),
    FileRefusalReason.tooManyFiles => l10n.fileRefusalTooManyFiles(limit),
    FileRefusalReason.tooLargeTogether => l10n.fileRefusalTooLargeTogether(
      limit,
    ),
    FileRefusalReason.fileTooLarge => l10n.fileRefusalFileTooLarge(name, limit),
    FileRefusalReason.fileUnreadable => l10n.fileRefusalFileUnreadable(name),
    FileRefusalReason.fileEmpty => l10n.fileRefusalFileEmpty(name),
    FileRefusalReason.fileUnsupported => l10n.fileRefusalFileUnsupported(name),
    FileRefusalReason.tooManyPages => l10n.fileRefusalTooManyPages(name, limit),
    FileRefusalReason.unpacksTooLarge => l10n.fileRefusalUnpacksTooLarge(
      name,
      limit,
    ),
    FileRefusalReason.notUtf8 => l10n.fileRefusalNotUtf8(name),
    FileRefusalReason.fileLocked => l10n.fileRefusalFileLocked(name),
    FileRefusalReason.tooMuchText => l10n.fileRefusalTooMuchText,
    FileRefusalReason.attachedElsewhere => l10n.fileRefusalAttachedElsewhere,
    FileRefusalReason.notRegenerated => l10n.fileRefusalNotRegenerated,
  };
}
