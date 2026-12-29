import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../l10n/core_strings.dart';
import '../../../models/chat_message.dart';
import '../models/direct_completion.dart';
import 'direct_chat_bridge.dart';

/// The action of the status line that says which attachments from earlier in
/// the chat the request for an answer left out. A status, not a field of
/// Conduit's own: Open WebUI stores and shows an answer's statuses, and so does
/// every UI here.
const String kAttachmentsLeftOutAction = 'attachments_left_out';

const _keyField = 'attachment';

/// What [request], as it goes to the model, has not of the attachments of
/// [messages], the branch it answers the last question of: left out for want of
/// room, lost, or gone with a turn that was summarized or cut.
List<DirectAttachment> directAttachmentsLeftOut(
  Iterable<DirectChatMessage> request, {
  required Iterable<ChatMessage> messages,
}) {
  final carried = {for (final message in request) ...message.attachments};
  final questions = messages.where(replaysDirectAttachments).toList();
  if (questions.isEmpty) return const [];
  // The question itself goes whole, or not at all.
  questions.removeLast();
  return [
    for (final question in questions)
      for (final attachment in directAttachmentsOf(question))
        if (!carried.contains(attachment.reference)) attachment,
  ];
}

/// A reference can be a picture itself, as text.
const int _maxReferenceCharacters = 2 * kDirectMaxDecodedImageBytes;

/// What the attachment ids of its message name [file] by, as [directAttachmentsOf]
/// has it. A server wrote the entry: only what is a text of a bounded length counts.
Set<String> directReferencesOf(Map<String, dynamic> file) => {
  for (final key in const ['url', 'id', 'data', 'file_id'])
    if (file[key] case final String reference
        when reference.length <= _maxReferenceCharacters &&
            reference.trim().isNotEmpty)
      normalizeDirectFileReference(reference),
};

/// The attachment [file], an entry of a message's files, is of. One that is known by
/// neither address nor id is told from others by its name; null without that too.
DirectAttachment? directAttachmentOf(Map<String, dynamic> file) {
  final name = directShownFileName(file['name']) ?? '';
  final reference = directReferencesOf(file).firstOrNull ?? name;
  return reference.isEmpty ? null : (reference: reference, name: name);
}

/// The status line for [leftOut], the attachments the request for the next
/// answer of [messages] leaves out; null when an earlier answer has said so of
/// each. A long chat leaves the same ones out of every later request, and says
/// it once.
ChatStatusUpdate? attachmentsLeftOutStatus(
  Iterable<DirectAttachment> leftOut, {
  required Iterable<ChatMessage> messages,
  required CoreStrings words,
}) {
  final left = {
    for (final (:reference, :name) in leftOut) _keyOf(reference): name,
  };
  for (final message in messages) {
    if (message.metadata?['archivedVariant'] == true) continue;
    for (final status in message.statusHistory) {
      if (status.action != kAttachmentsLeftOutAction) continue;
      for (final item in status.items) {
        left.remove(item.metadata?[_keyField]);
      }
    }
  }
  if (left.isEmpty) return null;
  return ChatStatusUpdate(
    action: kAttachmentsLeftOutAction,
    description: switch ([...left.values]) {
      [final name] when name.isNotEmpty => words.attachmentLeftOut(name),
      _ => words.attachmentsLeftOut(left.length),
    },
    done: true,
    items: [
      for (final MapEntry(:key, value: name) in left.entries)
        ChatStatusItem(title: name, metadata: {_keyField: key}),
    ],
  );
}

/// What tells the attachment at [reference] from another of its name, short
/// enough to store. A reference can be the picture itself: its length and both
/// ends tell it from others without reading megabytes at each answer.
String _keyOf(String reference) {
  const end = 2048;
  final sample = reference.length > 2 * end
      ? '${reference.length} ${reference.substring(0, end)}'
            '${reference.substring(reference.length - end)}'
      : reference;
  return sha256.convert(utf8.encode(sample)).toString().substring(0, 16);
}

/// [answer] with [status], once, or as it is without one.
ChatMessage withAttachmentsLeftOut(
  ChatMessage answer,
  ChatStatusUpdate? status,
) => status == null || answer.statusHistory.contains(status)
    ? answer
    : answer.copyWith(statusHistory: [...answer.statusHistory, status]);

/// [statuses] without the line of [kAttachmentsLeftOutAction], and that line:
/// it is no step of the answer, and stands on its own after them.
({List<ChatStatusUpdate> timeline, ChatStatusUpdate? leftOut})
splitAttachmentsLeftOut(List<ChatStatusUpdate> statuses) {
  bool isLeftOut(ChatStatusUpdate status) =>
      status.action == kAttachmentsLeftOutAction;
  final leftOut = statuses.where(isLeftOut).firstOrNull;
  return leftOut == null
      ? (timeline: statuses, leftOut: null)
      : (
          timeline: [
            for (final status in statuses)
              if (!isLeftOut(status)) status,
          ],
          leftOut: leftOut,
        );
}
