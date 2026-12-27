import 'package:freezed_annotation/freezed_annotation.dart';

import 'chats.dart';

part 'files.freezed.dart';
part 'files.g.dart';

/// The daemon's answer to `POST /upload`.
///
/// An HTTP route rather than an RPC method, and the reason is in the body:
/// the file is sent as raw bytes and streamed to the server, so a 200 MB
/// attachment never becomes a base64 string inside a JSON-RPC frame. The
/// *answer* is small and typed, so it travels as a protocol DTO like
/// everything else.
@freezed
abstract class UploadedFile with _$UploadedFile {
  const factory UploadedFile({
    /// The id Open WebUI assigned. This is what a turn refers to.
    required String id,
    required String name,
    required int size,
    String? contentType,
  }) = _UploadedFile;

  factory UploadedFile.fromJson(Map<String, dynamic> json) =>
      _$UploadedFileFromJson(json);
}

/// Params for `files.releaseHeld`: files held on this computer for a message
/// not sent (`/direct-files`, `/hermes-files`), let go at once: removed from
/// the composer, the draft cleared, or the message now going elsewhere.
/// Ids not held are ignored.
@freezed
abstract class HeldFileIds with _$HeldFileIds {
  const factory HeldFileIds({@Default(<String>[]) List<String> ids}) =
      _HeldFileIds;

  factory HeldFileIds.fromJson(Map<String, dynamic> json) =>
      _$HeldFileIdsFromJson(json);
}

/// Params for `files.resolveLink`: a link as the message holds it.
@freezed
abstract class FileLinkRef with _$FileLinkRef {
  const factory FileLinkRef({
    required String url,

    /// The account the message is shown for, whose server the link can name:
    /// no other account in charge is asked.
    required String accountId,
  }) = _FileLinkRef;

  factory FileLinkRef.fromJson(Map<String, dynamic> json) =>
      _$FileLinkRefFromJson(json);
}

/// Reply to `files.resolveLink`.
@freezed
abstract class FileLinkTarget with _$FileLinkTarget {
  const factory FileLinkTarget({
    /// The file to open, as one attached to a message; null for a link that
    /// opens as any other.
    ChatFileDto? file,
  }) = _FileLinkTarget;

  factory FileLinkTarget.fromJson(Map<String, dynamic> json) =>
      _$FileLinkTargetFromJson(json);
}
