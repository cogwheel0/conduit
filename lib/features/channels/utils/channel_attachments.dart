import '../../chat/services/file_attachment_service.dart' show LocalAttachment;

bool validateChannelAttachmentSize(int fileSize, int maxSizeMB) {
  final maxSizeBytes = maxSizeMB * 1024 * 1024;
  return fileSize <= maxSizeBytes;
}

String? contentTypeForChannelAttachment(LocalAttachment attachment) {
  return switch (attachment.extension) {
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.png' => 'image/png',
    '.gif' => 'image/gif',
    '.webp' => 'image/webp',
    '.heic' => 'image/heic',
    '.heif' => 'image/heif',
    '.bmp' => 'image/bmp',
    '.pdf' => 'application/pdf',
    '.txt' => 'text/plain',
    '.md' => 'text/markdown',
    '.csv' => 'text/csv',
    '.json' => 'application/json',
    '.mp4' => 'video/mp4',
    '.mov' => 'video/quicktime',
    '.mp3' => 'audio/mpeg',
    '.wav' => 'audio/wav',
    _ => null,
  };
}
