import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/services/file_refusal.dart';

const _over = 'over';

/// The decoded size of the image [dataUrl] of a message to Hermes. Refused
/// when it is damaged, over [maxBytes], or over what [otherBytes], the
/// message's other images, leave of [maxTotalBytes].
int hermesImageByteLength(
  String dataUrl, {
  required String? name,
  required int maxBytes,
  int? maxTotalBytes,
  int otherBytes = 0,
}) {
  final total = maxTotalBytes ?? maxBytes;
  final left = total - otherBytes;
  try {
    return decodedImageByteLength(
      dataUrl,
      maxDecodedBytes: maxBytes < left ? maxBytes : left,
      tooLargeMessage: _over,
    );
  } on DirectChatInputException catch (error) {
    throw error.message != _over
        ? HermesChatInputException(
            FileRefusal(FileRefusalReason.fileUnreadable, name: _shown(name)),
          )
        : hermesImagesTooLarge(
            maxBytes <= left ? maxBytes : total,
            // Too large by itself, whatever else the message holds.
            name: maxBytes <= left ? name ?? '' : null,
          );
  }
}

/// Images over [maxBytes] together, or the one called [name] over it alone.
HermesChatInputException hermesImagesTooLarge(int maxBytes, {String? name}) =>
    HermesChatInputException(
      name == null
          ? FileRefusal.over(FileRefusalReason.tooLargeTogether, maxBytes)
          : FileRefusal.over(
              FileRefusalReason.fileTooLarge,
              maxBytes,
              name: _shown(name),
            ),
    );

String? _shown(String? name) => name == null || name.trim().isEmpty
    ? null
    : sanitizeHermesDocumentFilename(name);
