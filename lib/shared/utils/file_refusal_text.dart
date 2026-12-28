import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart'
    show kHttpsOnlyError, kLibreChatHttpsOnlyError;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show failedForHttps;
import 'package:conduit_core/services/attachment_upload_retry.dart'
    show uploadOutcomeUnknown;
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/media_upload.dart'
    show kDirectChatOtherModelMessage, kTemporaryChatNotAllowedMessage;

/// What a [file] in the message box that failed says, as one text: the app's
/// words, and under them the server's own reason where there is one.
String failedFileText(AppLocalizations l10n, FileUploadState file) {
  final (:words, :reason) = failedFileWords(l10n, file);
  return reason == null ? words : '$words\n$reason';
}

/// What a [file] in the message box that failed says, beside its name: a
/// refusal leaves the name out. `reason` is the server's own, only under a
/// failure the app has no words of its own for.
({String words, String? reason}) failedFileWords(
  AppLocalizations l10n,
  FileUploadState file,
) => switch (_knownFailure(l10n, file)) {
  final words? => (words: words, reason: null),
  null => (
    words: l10n.workspaceKnowledgeUploadFailed,
    reason: file.serverReason,
  ),
};

String? _knownFailure(AppLocalizations l10n, FileUploadState file) {
  if (file.refusal case FileRefusal(:final reason, :final limit)) {
    return fileRefusalText(l10n, FileRefusal(reason, limit: limit));
  }
  if (uploadOutcomeUnknown(file.error)) return l10n.fileMayHaveArrived;
  return switch (file.error?.trim()) {
    // A share, a shortcut or a retry refused for Hermes here.
    kHermesFilesOnlyInHermesChatsMessage => l10n.hermesFilesOnlyInHermesChats,
    kDirectModelUnavailableMessage => l10n.chatBackendModelUnavailable,
    kDirectChatOtherModelMessage => l10n.chatStaysOnDeviceNeedsDirectModel,
    kTemporaryChatNotAllowedMessage => l10n.temporaryChatFileNotUploaded,
    kHttpsOnlyError => l10n.serverTakesFilesHttpsOnly,
    kLibreChatHttpsOnlyError => l10n.answerErrorLibreChatHttpsOnly,
    _ => null,
  };
}

/// Why sending a file failed with [error]: the server's address, or
/// [otherwise].
String fileNotSentText(AppLocalizations l10n, Object error, String otherwise) =>
    failedForHttps(error) ? l10n.serverTakesFilesHttpsOnly : otherwise;

/// What the user is told of [refusal], a file not taken for a message.
String fileRefusalText(AppLocalizations l10n, FileRefusal refusal) {
  final name = refusal.name ?? l10n.attachmentLabel;
  final limit = refusal.limit ?? 0;
  return switch (refusal.reason) {
    FileRefusalReason.imagesNotTaken => l10n.fileRefusalImagesNotTaken,
    FileRefusalReason.modelReadsNoImages => l10n.fileRefusalModelReadsNoImages,
    FileRefusalReason.imageModelTakesNoImages =>
      l10n.fileRefusalImageModelTakesNoImages,
    FileRefusalReason.pictureNeedsWords => l10n.fileRefusalPictureNeedsWords,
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
    FileRefusalReason.tooMuchChatPdfText => l10n.fileRefusalTooMuchChatPdfText,
    FileRefusalReason.attachedElsewhere => l10n.fileRefusalAttachedElsewhere,
    FileRefusalReason.attachedForAnotherModel =>
      l10n.fileRefusalAttachedForAnotherModel(name),
    FileRefusalReason.notSentWithEdit => l10n.fileRefusalNotSentWithEdit(name),
    FileRefusalReason.uploadsNotAllowed => l10n.fileRefusalUploadsNotAllowed,
    FileRefusalReason.notRegenerated => l10n.fileRefusalNotRegenerated,
  };
}
