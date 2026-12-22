import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/local_document_extraction_service.dart';

const int kDirectMaxDecodedImageBytes = 20 * 1024 * 1024;

/// A message a Direct model's request cannot be made of, in words of its own.
class DirectChatInputException implements Exception {
  const DirectChatInputException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A file prepared for a Direct model that has gone. It is about the model, so
/// no [FileRefusal]; a file keeps its error as text.
const String kDirectModelUnavailableMessage =
    'The selected direct model is no longer available.';

/// A [DirectChatInputException] for a file or an image of the message, which
/// the app says in its own words ([FileRefusal]).
final class DirectFileRefusedException extends DirectChatInputException
    implements FileRefusalException {
  const DirectFileRefusedException(this.refusal) : super('');

  @override
  final FileRefusal refusal;

  /// Whether it is over a size limit, rather than damaged.
  bool get isTooLarge =>
      refusal.reason == FileRefusalReason.tooLargeTogether ||
      refusal.reason == FileRefusalReason.fileTooLarge;

  @override
  String get message => '$refusal';
}

/// [name] as a refusal shows it, sanitized; null for none.
String? directShownFileName(Object? name) =>
    name is String && name.trim().isNotEmpty
    ? sanitizeLocalDocumentFilename(name)
    : null;

/// Returns the decoded byte size without allocating or copying the payload.
/// Refused when the image is damaged or over [maxDecodedBytes] by itself; what
/// a message's images may be together is the caller's to check.
int decodedImageByteLength(
  String dataUrl, {
  int maxDecodedBytes = kDirectMaxDecodedImageBytes,
}) {
  final tooLarge = DirectFileRefusedException(
    FileRefusal.over(FileRefusalReason.fileTooLarge, maxDecodedBytes),
  );
  const damaged = DirectFileRefusedException(
    FileRefusal(FileRefusalReason.fileUnreadable),
  );
  if (maxDecodedBytes <= 0) {
    throw tooLarge;
  }
  const maxMetadataCharacters = 256;
  final maxPayloadCharacters = ((maxDecodedBytes + 2) ~/ 3) * 4;
  if (dataUrl.length > maxMetadataCharacters + 1 + maxPayloadCharacters) {
    throw tooLarge;
  }
  final comma = dataUrl.indexOf(',');
  if (!dataUrl.startsWith('data:image/') ||
      comma < 0 ||
      comma > maxMetadataCharacters) {
    throw damaged;
  }
  final metadata = dataUrl.substring(0, comma).toLowerCase();
  if (!metadata.endsWith(';base64')) {
    throw damaged;
  }
  final payloadStart = comma + 1;
  final payloadLength = dataUrl.length - payloadStart;
  if (payloadLength <= 0) {
    throw damaged;
  }
  if (payloadLength > maxPayloadCharacters) {
    throw tooLarge;
  }
  var padding = 0;
  for (var index = payloadStart; index < dataUrl.length; index++) {
    final code = dataUrl.codeUnitAt(index);
    final isAlphabet =
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A) ||
        (code >= 0x30 && code <= 0x39) ||
        code == 0x2B ||
        code == 0x2F;
    if (isAlphabet && padding == 0) continue;
    if (code == 0x3D && index >= dataUrl.length - 2) {
      padding++;
      continue;
    }
    throw damaged;
  }
  if (payloadLength % 4 == 1 || (padding > 0 && payloadLength % 4 != 0)) {
    throw damaged;
  }
  final decodedBytes = (payloadLength * 3 ~/ 4) - padding;
  if (decodedBytes > maxDecodedBytes) {
    throw tooLarge;
  }
  return decodedBytes;
}
