import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show mentionsGoAsMarkup;
import 'package:conduit_core/features/chat/composer/composer_mentions.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// [text] in Open WebUI's wire format: each of [mentions] (UTF-16 offsets,
/// as a Dart string counts them) replaced by its token, `<@U:id|Name>` or
/// `<$id|Name>`, by the core's tracker -- what mobile's composer sends. [text]
/// itself for a [model] whose backend does not read them. Null in a channel,
/// which has none, and in the queue, which knows it only as a message goes.
String composerWireText(
  String text,
  List<ComposerMentionDto> mentions, {
  required Model? model,
}) {
  if (mentions.isEmpty || !mentionsGoAsMarkup(model)) return text;
  final tracker = ComposerMentionTracker();
  for (final mention in mentions) {
    if (mention.start < 0 ||
        mention.end > text.length ||
        mention.start >= mention.end) {
      continue;
    }
    tracker.add(
      mention.start,
      mention.end,
      idType: mention.idType,
      id: mention.id,
      label: mention.label,
      kind: switch (mention.kind) {
        MentionKind.entity => ComposerMentionKind.entity,
        MentionKind.skill => ComposerMentionKind.skill,
      },
    );
  }
  return tracker.toWireFormat(text);
}

/// What the user's [text] is drawn as (the core's `shownQuestionText`), or
/// null where that is [text] itself.
String? shownTextOf(String text) {
  final shown = shownQuestionText(text);
  return shown == text ? null : shown;
}

/// The core's context attachment for what a window sent.
ChatContextAttachment contextFromDto(ContextAttachmentDto dto) =>
    ChatContextAttachment(
      id: dto.id,
      type: switch (dto.kind) {
        ContextAttachmentKind.web => ChatContextAttachmentType.web,
        ContextAttachmentKind.youtube => ChatContextAttachmentType.youtube,
        ContextAttachmentKind.knowledge => ChatContextAttachmentType.knowledge,
        ContextAttachmentKind.note => ChatContextAttachmentType.note,
      },
      displayName: dto.name,
      url: dto.url,
      content: dto.content,
      collectionName: dto.collectionName,
      fileId: dto.fileId,
    );

/// [attachment] as the windows see it.
ContextAttachmentDto contextToDto(ChatContextAttachment attachment) =>
    ContextAttachmentDto(
      id: attachment.id,
      kind: switch (attachment.type) {
        ChatContextAttachmentType.web => ContextAttachmentKind.web,
        ChatContextAttachmentType.youtube => ContextAttachmentKind.youtube,
        ChatContextAttachmentType.knowledge => ContextAttachmentKind.knowledge,
        ChatContextAttachmentType.note => ContextAttachmentKind.note,
      },
      name: attachment.displayName,
      url: attachment.url,
      content: attachment.content,
      collectionName: attachment.collectionName,
      fileId: attachment.fileId,
    );
