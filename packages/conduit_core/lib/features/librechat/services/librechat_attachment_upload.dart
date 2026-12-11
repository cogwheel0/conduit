import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken, DioException, RequestOptions;
import 'package:image/image.dart' show findDecoderForData;
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart'
    show libreChatErrorOf;

/// LibreChat's own limit on one file when its server does not say.
const int kLibreChatDefaultServerFileSizeLimit = 512 * 1024 * 1024;

/// The largest file [api]'s server takes: its `serverFileSizeLimit`, in
/// megabytes, else LibreChat's own 512 MB. Cancelling [cancelToken] ends the
/// wait with an error rather than the default.
Future<int> libreChatServerFileSizeLimit(
  LibreChatApiService api, {
  CancelToken? cancelToken,
}) async {
  const megabyte = 1024 * 1024;
  try {
    final config = await api.fileConfig(cancelToken: cancelToken);
    final limit = config['serverFileSizeLimit'];
    if (limit is num && limit >= 0) return (limit * megabyte).floor();
  } catch (_) {
    if (cancelToken?.isCancelled ?? false) rethrow;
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

/// A picture's size from its header, which LibreChat files apart as an
/// image ([uploadLibreChatAttachment]'s `imageSize`); null for one it cannot
/// read, which then goes as a file.
({int width, int height})? libreChatImageSize(Uint8List bytes) {
  try {
    final info = findDecoderForData(bytes)?.startDecode(bytes);
    if (info == null || info.width <= 0 || info.height <= 0) return null;
    return (width: info.width, height: info.height);
  } on Object {
    return null;
  }
}

/// Uploads one attachment to [target]'s LibreChat server, which keeps it
/// for the turn that names it, and answers with the server's record, its
/// `file_id` the id the turn names.
///
/// Refused before anything is sent when it is larger than the server
/// takes ([limit], when the caller already asked it, else asked here).
/// [imageSize] marks an image (LibreChat stores images apart); the host
/// reads it, and turns a format LibreChat cannot read into JPEG first.
Future<Map<String, dynamic>> uploadLibreChatAttachment({
  required LibreChatApiService api,
  required LibreChatTarget target,
  required Uint8List bytes,
  required String name,
  String? mimeType,
  ({int width, int height})? imageSize,
  void Function(int sent, int total)? onProgress,
  CancelToken? cancelToken,
  int? limit,
}) async {
  limit ??= await libreChatServerFileSizeLimit(api, cancelToken: cancelToken);
  if (cancelToken?.isCancelled ?? false) {
    throw libreChatErrorOf(
      DioException.requestCancelled(
        requestOptions: RequestOptions(path: '/api/files'),
        reason: 'cancelled',
      ),
    );
  }
  if (bytes.length > limit) {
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
