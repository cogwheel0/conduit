import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';

/// LibreChat's own limit on one file when its server does not say.
const int kLibreChatDefaultServerFileSizeLimit = 512 * 1024 * 1024;

/// The largest file [api]'s server takes: its `serverFileSizeLimit`, in
/// megabytes, else LibreChat's own 512 MB.
Future<int> libreChatServerFileSizeLimit(LibreChatApiService api) async {
  const megabyte = 1024 * 1024;
  try {
    final limit = (await api.fileConfig())['serverFileSizeLimit'];
    if (limit is num && limit >= 0) return (limit * megabyte).floor();
  } catch (_) {
    // A server that cannot say keeps LibreChat's default.
  }
  return kLibreChatDefaultServerFileSizeLimit;
}

/// The type LibreChat checks a file against, from its name; null for a
/// name it has no type for.
String? libreChatMimeType(String fileName) {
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

/// Uploads one attachment to [target]'s LibreChat server, which keeps it
/// for the turn that names it, and answers with the server's record, its
/// `file_id` the id the turn names.
///
/// Refused before anything is sent when it is larger than the server
/// takes. [imageSize] marks an image (LibreChat stores images apart); the
/// host reads it, and turns a format LibreChat cannot read into JPEG first.
Future<Map<String, dynamic>> uploadLibreChatAttachment({
  required LibreChatApiService api,
  required LibreChatTarget target,
  required Uint8List bytes,
  required String name,
  String? mimeType,
  ({int width, int height})? imageSize,
  void Function(int sent, int total)? onProgress,
  CancelToken? cancelToken,
}) async {
  if (bytes.length > await libreChatServerFileSizeLimit(api)) {
    throw const LibreChatApiException(
      message: 'This file is larger than the LibreChat server accepts.',
    );
  }
  final fileId = const Uuid().v4();
  final record = await api.uploadFile(
    bytes: bytes,
    filename: name,
    fileId: fileId,
    endpoint: target.endpoint,
    endpointType: target.endpointType,
    mimeType: mimeType ?? libreChatMimeType(name),
    imageSize: imageSize,
    agentId: target.agentId,
    onProgress: onProgress,
    cancelToken: cancelToken,
  );
  final serverId = record['file_id'];
  return <String, dynamic>{
    ...record,
    'file_id': serverId is String ? serverId : fileId,
  };
}
