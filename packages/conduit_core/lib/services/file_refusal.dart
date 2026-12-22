import 'package:conduit_core/l10n/core_strings.dart';
import 'package:meta/meta.dart';

/// Why a file was not taken for a message. Each is one sentence of the app's
/// (`fileRefusal…` in `lib/l10n/app_en.arb`): reasons that tell the user the
/// same thing are one.
enum FileRefusalReason {
  /// The Hermes server reads no images.
  imagesNotTaken,

  /// The Hermes server reads no PDFs.
  pdfNotTaken,

  /// More than [FileRefusal.limit] images.
  tooManyImages,

  /// More than [FileRefusal.limit] files.
  tooManyFiles,

  /// All of them together are over [FileRefusal.limit] MB.
  tooLargeTogether,

  /// The named file is over [FileRefusal.limit] MB.
  fileTooLarge,

  /// The named file is gone, damaged or not what its name says.
  fileUnreadable,

  /// The named file has nothing in it, or no text.
  fileEmpty,

  /// The named file is of a type that is not read.
  fileUnsupported,

  /// The named PDF has more than [FileRefusal.limit] pages.
  tooManyPages,

  /// The named file is over [FileRefusal.limit] MB once unpacked.
  unpacksTooLarge,

  /// The named file is no UTF-8 text, though its name says text.
  notUtf8,

  /// The named file needs a password.
  fileLocked,

  /// They hold more text than a message takes.
  tooMuchText,

  /// Files Hermes was not given here: on another server, or attached for
  /// another connection.
  attachedElsewhere,

  /// An answer to a message with files, asked for again.
  notRegenerated,
}

/// A file not taken for a message: a [reason], and what its sentence names.
@immutable
final class FileRefusal {
  const FileRefusal(this.reason, {this.name, this.limit});

  /// Over a limit given in [bytes].
  FileRefusal.over(this.reason, int bytes, {this.name})
    : limit = (bytes / (1024 * 1024)).ceil();

  final FileRefusalReason reason;

  /// The file's own name, sanitized: never a path. Null where the reason is
  /// about no one file, or the file has no name.
  final String? name;

  /// How many files, images or pages, or how many MB.
  final int? limit;

  @override
  bool operator ==(Object other) =>
      other is FileRefusal &&
      other.reason == reason &&
      other.name == name &&
      other.limit == limit;

  @override
  int get hashCode => Object.hash(reason, name, limit);

  /// For logs: without the name.
  @override
  String toString() => 'FileRefusal(${reason.name}, limit: $limit)';
}

/// An exception a [FileRefusal] is the whole of.
abstract interface class FileRefusalException implements Exception {
  FileRefusal get refusal;
}

/// Why a send that never reached the chat was refused for its files; null for
/// any other failure.
FileRefusal? fileRefusalOf(Object error) =>
    error is FileRefusalException ? error.refusal : null;

/// [refusal] in English, for what has room for text alone: an answer's stored
/// error, which Open WebUI's own pages show too, and a queue told over the
/// protocol beside its
/// code. A UI words a refusal itself, in the app's language.
String fileRefusalStoredText(FileRefusal refusal) {
  final words = CoreStrings.of('en');
  final name = refusal.name ?? words.attachmentLabel;
  final limit = refusal.limit ?? 0;
  return switch (refusal.reason) {
    FileRefusalReason.imagesNotTaken => words.fileRefusalImagesNotTaken,
    FileRefusalReason.pdfNotTaken => words.fileRefusalPdfNotTaken,
    FileRefusalReason.tooManyImages => words.fileRefusalTooManyImages(limit),
    FileRefusalReason.tooManyFiles => words.fileRefusalTooManyFiles(limit),
    FileRefusalReason.tooLargeTogether => words.fileRefusalTooLargeTogether(
      limit,
    ),
    FileRefusalReason.fileTooLarge => words.fileRefusalFileTooLarge(
      name,
      limit,
    ),
    FileRefusalReason.fileUnreadable => words.fileRefusalFileUnreadable(name),
    FileRefusalReason.fileEmpty => words.fileRefusalFileEmpty(name),
    FileRefusalReason.fileUnsupported => words.fileRefusalFileUnsupported(name),
    FileRefusalReason.tooManyPages => words.fileRefusalTooManyPages(
      name,
      limit,
    ),
    FileRefusalReason.unpacksTooLarge => words.fileRefusalUnpacksTooLarge(
      name,
      limit,
    ),
    FileRefusalReason.notUtf8 => words.fileRefusalNotUtf8(name),
    FileRefusalReason.fileLocked => words.fileRefusalFileLocked(name),
    FileRefusalReason.tooMuchText => words.fileRefusalTooMuchText,
    FileRefusalReason.attachedElsewhere => words.fileRefusalAttachedElsewhere,
    FileRefusalReason.notRegenerated => words.fileRefusalNotRegenerated,
  };
}

/// The reason a stored error is [fileRefusalStoredText] of, for the two an
/// answer can end with; null for any other text.
FileRefusalReason? fileRefusalOfStoredText(String? text) {
  final stored = text?.trim();
  for (final reason in const [
    FileRefusalReason.attachedElsewhere,
    FileRefusalReason.notRegenerated,
  ]) {
    if (stored == fileRefusalStoredText(FileRefusal(reason))) return reason;
  }
  return null;
}
