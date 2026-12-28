import 'package:conduit_core/l10n/core_strings.dart';
import 'package:meta/meta.dart';

/// Why a file was not taken for a message. Each is one sentence of the app's
/// (`fileRefusal…` in `lib/l10n/app_en.arb`): reasons that tell the user the
/// same thing are one.
enum FileRefusalReason {
  /// The Hermes server reads no images.
  imagesNotTaken,

  /// The Direct model reads no images.
  modelReadsNoImages,

  /// The model that makes pictures takes none to make them from.
  imageModelTakesNoImages,

  /// A picture is made from words too, and the message has none.
  pictureNeedsWords,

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

  /// The chat's earlier messages have more PDFs, or more text in them, than
  /// goes along.
  tooMuchChatPdfText,

  /// Files Hermes was not given here: on another server, or attached for
  /// another connection.
  attachedElsewhere,

  /// The named file was attached for a model of another backend.
  attachedForAnotherModel,

  /// As [attachedForAnotherModel], in an edited message, whose files the
  /// editor cannot change.
  notSentWithEdit,

  /// The Open WebUI account may not add files.
  uploadsNotAllowed,

  /// An answer to a message with files, asked for again.
  notRegenerated;

  /// Whether the same file can be taken later: it is there again, or the model
  /// it was attached for is.
  bool get canPass => switch (this) {
    fileUnreadable || attachedForAnotherModel => true,
    imagesNotTaken ||
    modelReadsNoImages ||
    imageModelTakesNoImages ||
    pictureNeedsWords ||
    pdfNotTaken ||
    tooManyImages ||
    tooManyFiles ||
    tooLargeTogether ||
    fileTooLarge ||
    fileEmpty ||
    fileUnsupported ||
    tooManyPages ||
    unpacksTooLarge ||
    notUtf8 ||
    fileLocked ||
    tooMuchText ||
    tooMuchChatPdfText ||
    attachedElsewhere ||
    notSentWithEdit ||
    uploadsNotAllowed ||
    notRegenerated => false,
  };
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
/// protocol, beside its code. A UI words a refusal itself, in the app's
/// language.
String fileRefusalStoredText(FileRefusal refusal) =>
    fileRefusalSentence(refusal, CoreStrings.of('en'));

/// What the user is told of [refusal], in the language of [words].
String fileRefusalSentence(FileRefusal refusal, CoreStrings words) {
  final name = refusal.name ?? words.attachmentLabel;
  final limit = refusal.limit ?? 0;
  return switch (refusal.reason) {
    FileRefusalReason.imagesNotTaken => words.fileRefusalImagesNotTaken,
    FileRefusalReason.modelReadsNoImages =>
      words.fileRefusalModelReadsNoImages,
    FileRefusalReason.imageModelTakesNoImages =>
      words.fileRefusalImageModelTakesNoImages,
    FileRefusalReason.pictureNeedsWords => words.fileRefusalPictureNeedsWords,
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
    FileRefusalReason.tooMuchChatPdfText => words.fileRefusalTooMuchChatPdfText,
    FileRefusalReason.attachedElsewhere => words.fileRefusalAttachedElsewhere,
    FileRefusalReason.attachedForAnotherModel =>
      words.fileRefusalAttachedForAnotherModel(name),
    FileRefusalReason.notSentWithEdit => words.fileRefusalNotSentWithEdit(name),
    FileRefusalReason.uploadsNotAllowed => words.fileRefusalUploadsNotAllowed,
    FileRefusalReason.notRegenerated => words.fileRefusalNotRegenerated,
  };
}

/// The refusal a stored error is [fileRefusalStoredText] of, with the values
/// its sentence names; null for any other text.
FileRefusal? fileRefusalOfStoredText(String? text) {
  final stored = text?.trim() ?? '';
  if (stored.isEmpty) return null;
  for (final (refusal, pattern) in _storedPatterns) {
    final match = pattern.firstMatch(stored);
    if (match == null) continue;
    return FileRefusal(
      refusal.reason,
      name: refusal.name == null ? null : _namedIn(match),
      limit: refusal.limit == null
          ? null
          : match.groupNames.contains('limit')
          ? int.parse(match.namedGroup('limit')!)
          : 1,
    );
  }
  return null;
}

/// The file's name in a sentence; null for the word that stands for none.
String? _namedIn(RegExpMatch match) {
  final name = match.namedGroup('name');
  return name == CoreStrings.of('en').attachmentLabel ? null : name;
}

/// Each sentence [fileRefusalStoredText] makes, as the pattern of it. The text
/// matched may be a server's, so a number no limit has is no match.
final List<(FileRefusal, RegExp)> _storedPatterns = () {
  const name = '\u0001';
  const limit = 987654;
  return [
    for (final reason in FileRefusalReason.values)
      for (final number in [
        limit,
        // One of something is worded apart, with no number to read.
        if (reason == FileRefusalReason.tooManyImages ||
            reason == FileRefusalReason.tooManyFiles)
          1,
      ])
        () {
          final sentence = fileRefusalStoredText(
            FileRefusal(reason, name: name, limit: number),
          );
          return (
            FileRefusal(
              reason,
              name: sentence.contains(name) ? name : null,
              limit: sentence.contains('$number') ? number : null,
            ),
            RegExp(
              '^${RegExp.escape(sentence).replaceFirst(name, '(?<name>.+)').replaceFirst('$limit', r'(?<limit>\d{1,9})')}\$',
            ),
          );
        }(),
  ];
}();
