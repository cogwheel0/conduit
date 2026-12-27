import 'dart:convert';

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:path/path.dart' as path;

/// One of the things an unsent message holds beside its words, as its draft
/// stores it (`ComposerItems`).
sealed class StoredComposerItem {
  const StoredComposerItem();

  Map<String, Object?> _toJson();

  String encode() => jsonEncode(_toJson());

  /// Null for one that this version of the app can't read.
  static StoredComposerItem? decode(String payload) {
    try {
      return switch (jsonDecode(payload)) {
        {'kind': 'file'} && final Map<String, dynamic> file =>
          StoredComposerFile._fromJson(file),
        {'kind': 'context'} && final Map<String, dynamic> context =>
          StoredComposerContext._fromJson(context),
        _ => null,
      };
    } on Object {
      return null;
    }
  }

  /// The names of the files that uploads of [payload] go by.
  static Iterable<String> fileNames(String payload) => switch (decode(payload)) {
    StoredComposerFile(:final kept, :final source) => [
      ?kept,
      if (source != null) path.basename(source),
    ],
    _ => const [],
  };

  /// The name of the file that [payload] keeps in the app's own folder.
  static String? keptName(String payload) => switch (jsonDecode(payload)) {
    {'kept': final String name} => name,
    _ => null,
  };
}

final class StoredComposerFile extends StoredComposerItem {
  const StoredComposerFile({
    required this.name,
    required this.size,
    this.failed = false,
    this.error,
    this.refusal,
    this.kept,
    this.source,
    this.fileId,
    this.isImage,
    this.destination,
    this.account,
  });

  final String name;
  final int size;

  /// Whether it is only tried again when the person asks for that.
  final bool failed;

  /// Why, as `FileUploadState` has it: a server's refusal is in [error].
  final String? error;
  final FileRefusal? refusal;

  /// Its name in the app's own folder (`keptFile`), if it lies there.
  final String? kept;

  /// Where it was attached from, when that is another file than [kept].
  final String? source;

  /// The server's id, once it has it. How far one without had come is told by
  /// its stored upload, if there is one (`AttachmentQueue`).
  final String? fileId;
  final bool? isImage;

  /// Where it was going (`AttachedFor`), once that was known.
  final AttachmentDestination? destination;
  final String? account;

  @override
  Map<String, Object?> _toJson() => {
    'kind': 'file',
    'name': name,
    'size': size,
    if (failed) 'failed': true,
    'error': ?error,
    if (refusal case final refusal?)
      'refusal': {
        'reason': refusal.reason.name,
        'name': ?refusal.name,
        'limit': ?refusal.limit,
      },
    'kept': ?kept,
    'source': ?source,
    'fileId': ?fileId,
    'image': ?isImage,
    'to': ?destination?.name,
    'account': ?account,
  };

  factory StoredComposerFile._fromJson(Map<String, dynamic> json) =>
      StoredComposerFile(
        name: json['name'] as String,
        size: json['size'] as int,
        failed: json['failed'] == true,
        error: json['error'] as String?,
        refusal: switch (json['refusal']) {
          {'reason': final String reason} && final Map<String, dynamic> refusal =>
            FileRefusal(
              FileRefusalReason.values.byName(reason),
              name: refusal['name'] as String?,
              limit: refusal['limit'] as int?,
            ),
          _ => null,
        },
        kept: json['kept'] as String?,
        source: json['source'] as String?,
        fileId: json['fileId'] as String?,
        isImage: json['image'] as bool?,
        destination: switch (json['to']) {
          final String name => AttachmentDestination.values.byName(name),
          _ => null,
        },
        account: json['account'] as String?,
      );
}

final class StoredComposerContext extends StoredComposerItem {
  const StoredComposerContext(this.attachment);

  final ChatContextAttachment attachment;

  @override
  Map<String, Object?> _toJson() => {
    'kind': 'context',
    'id': attachment.id,
    'type': attachment.type.name,
    'name': attachment.displayName,
    'url': ?attachment.url,
    'content': ?attachment.content,
    'collection': ?attachment.collectionName,
    'fileId': ?attachment.fileId,
  };

  factory StoredComposerContext._fromJson(Map<String, dynamic> json) =>
      StoredComposerContext(
        ChatContextAttachment(
          id: json['id'] as String,
          type: ChatContextAttachmentType.values.byName(json['type'] as String),
          displayName: json['name'] as String,
          url: json['url'] as String?,
          content: json['content'] as String?,
          collectionName: json['collection'] as String?,
          fileId: json['fileId'] as String?,
        ),
      );
}
