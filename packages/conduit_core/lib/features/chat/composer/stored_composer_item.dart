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

/// What was picked in the words of a plain draft, stored with its items: a host
/// whose windows keep their drafts writes and reads it. Here only the places in the
/// words count, `start` and `end`: they move as the words do. The phones' drafts
/// have what was picked in their own text.
abstract final class StoredPicks {
  static bool isOne(String payload) => _of(payload) != null;

  static List<dynamic>? _of(String payload) {
    try {
      return switch (jsonDecode(payload)) {
        {'kind': 'mentions', 'mentions': final List<dynamic> picks} => picks,
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  /// All [parts] as one, each moved [by] so much; null where nothing is picked.
  static String? joined(Iterable<({String payload, int by})> parts) {
    final picks = {
      for (final (:payload, :by) in parts)
        for (final pick in _of(payload) ?? const [])
          if (pick case {'start': final int start, 'end': final int end})
            jsonEncode({...pick, 'start': start + by, 'end': end + by}),
    };
    if (picks.isEmpty) return null;
    return '{"kind":"mentions","mentions":[${picks.join(',')}]}';
  }
}

/// Something unsent that comes together with more in one draft, and the model it is
/// for: none where nobody picked one. Without anything it [holds], it has no say.
typedef UnsentPart = ({bool holds, StoredComposerModel? model});

/// The model that somebody picked for a new chat, by hand or by a link that names
/// it: its unsent words are for that one. It is stored with the draft's items, but
/// only `ComposerDraftStore` finds it there (`readModel`). A version of the app
/// that doesn't know it leaves it where it is.
final class StoredComposerModel {
  const StoredComposerModel({
    required this.id,
    required this.name,
    required this.service,
    this.hermesOwner,
    this.usual = false,
  });

  /// The words here are for more than one: somebody has to say which.
  static const undecided = StoredComposerModel(id: '', name: '', service: '');

  /// The model's own id, and whose it is (`ModelService.storedAs`).
  final String id;
  final String service;
  final String name;

  /// The Hermes connection it is the agent of (`hermesDraftOwnerProvider`): each
  /// one's has the same id.
  final String? hermesOwner;

  /// Of a message on its way: nobody picked it, it was the one that words without
  /// a pick go to.
  final bool usual;

  bool get isUndecided => id.isEmpty;

  bool isSameAs(StoredComposerModel other) =>
      id == other.id &&
      service == other.service &&
      hermesOwner == other.hermesOwner;

  /// As a draft keeps it: its words are for this one, whatever is usual by then.
  StoredComposerModel get _asPicked => !usual ? this : StoredComposerModel(
    id: id,
    name: name,
    service: service,
    hermesOwner: hermesOwner,
  );

  String encode() => jsonEncode({
    'kind': 'model',
    'id': id,
    'name': name,
    'service': service,
    'hermesOwner': ?hermesOwner,
    if (usual) 'usual': true,
  });

  /// Whether [payload] is one, also one that a later version wrote.
  static bool isOne(String payload) {
    try {
      return switch (jsonDecode(payload)) {
        {'kind': 'model'} => true,
        _ => false,
      };
    } on FormatException {
      return false;
    }
  }

  /// What a draft with [payloads] is for: none where nobody picked one.
  static StoredComposerModel? among(Iterable<String> payloads) => whereMet([
    for (final payload in payloads)
      if (isOne(payload)) (holds: true, model: _decode(payload)),
  ]);

  /// The one a message with [payloads] was sent to, and whether that was picked.
  static StoredComposerModel? ofMessage(Iterable<String> payloads) =>
      switch (payloads.where(isOne).firstOrNull) {
        final payload? => _decode(payload),
        null => null,
      };

  static StoredComposerModel _decode(String payload) =>
      switch (jsonDecode(payload)) {
        {
          'id': final String id,
          'name': final String name,
          'service': final String service,
        } && final Map<String, dynamic> model => StoredComposerModel(
          id: id,
          name: name,
          service: service,
          hermesOwner: model['hermesOwner'] as String?,
          usual: model['usual'] == true,
        ),
        _ => undecided,
      };

  /// The model of a draft in which [parts] are together from now on: drafts, and
  /// messages that never got to their server. The one place that says so.
  ///
  /// Words for one model never go to another because they met. So one model for
  /// all that holds anything, or [undecided]. What nobody picked a model for goes
  /// with a message that nobody picked one for either.
  static StoredComposerModel? whereMet(Iterable<UnsentPart> parts) {
    final models = [
      for (final part in parts)
        if (part.holds) part.model,
    ];
    final named = models.nonNulls;
    if (named.isEmpty) return null;
    final one = named.first;
    final isOne = named.every(one.isSameAs);
    final unpicked = named.length < models.length;
    return isOne && (!unpicked || named.any((model) => model.usual))
        ? one._asPicked
        : undecided;
  }
}

/// Whether both are the same thing beside a message's words, whatever became of
/// its upload or its copy since: not another file of that name where a server's id
/// tells them apart.
bool sameComposerItem(String one, String other) => switch ((
  StoredComposerItem.decode(one),
  StoredComposerItem.decode(other),
)) {
  (final StoredComposerFile one, final StoredComposerFile other) =>
    one.fileId != null && other.fileId != null
        ? one.fileId == other.fileId
        : (one.name, one.size) == (other.name, other.size),
  (final StoredComposerContext one, final StoredComposerContext other) =>
    one.attachment.id == other.attachment.id,
  _ => one == other,
};

final class StoredComposerFile extends StoredComposerItem {
  const StoredComposerFile({
    this.id,
    required this.name,
    required this.size,
    this.failed = false,
    this.unsure = false,
    this.error,
    this.refusal,
    this.kept,
    this.source,
    this.fileId,
    this.isImage,
    this.destination,
    this.account,
  });

  /// Its own, whatever its name and path. An item stored without one is given
  /// one as it is read.
  final String? id;
  final String name;
  final int size;

  /// Whether it is only tried again when the person asks for that.
  final bool failed;

  /// Whether a server may have it, though none said so. Only its id there, or
  /// the person, ends that: not another try that came to nothing.
  final bool unsure;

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

  /// This file with what is known of its upload.
  StoredComposerFile told({
    required String id,
    required String? fileId,
    required bool failed,
    required bool unsure,
    required String? error,
  }) => StoredComposerFile(
    id: id,
    name: name,
    size: size,
    kept: kept,
    source: source,
    fileId: fileId,
    failed: failed && fileId == null,
    unsure: unsure && fileId == null,
    error: fileId == null ? error : null,
    refusal: refusal,
    isImage: isImage,
    destination: destination,
    account: account,
  );

  /// This file as [now] has it, with all that only this one still knows: where
  /// its copy lies, its id on the server, and that a server may have it.
  StoredComposerFile updatedBy(StoredComposerFile now) => StoredComposerFile(
    id: id,
    name: now.name,
    size: now.size,
    kept: kept ?? now.kept,
    source: kept == null ? now.source : source,
    fileId: now.fileId ?? fileId,
    failed: now.failed && (now.fileId ?? fileId) == null,
    unsure: (unsure || now.unsure) && (now.fileId ?? fileId) == null,
    error: now.error,
    refusal: now.refusal,
    isImage: now.isImage ?? isImage,
    destination: now.destination ?? destination,
    account: now.account ?? account,
  );

  @override
  Map<String, Object?> _toJson() => {
    'kind': 'file',
    'id': ?id,
    'name': name,
    'size': size,
    if (failed) 'failed': true,
    if (unsure) 'unsure': true,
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
        id: json['id'] as String?,
        name: json['name'] as String,
        size: json['size'] as int,
        failed: json['failed'] == true,
        unsure: json['unsure'] == true,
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
