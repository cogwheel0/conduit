import '../../../l10n/core_strings.dart';
import '../../../models/chat_message.dart';

/// The action of the status line that says which attachments of earlier
/// messages the request for an answer left out. A status, not a field of
/// Conduit's own: Open WebUI stores and shows an answer's statuses, and so does
/// every UI here.
const String kAttachmentsLeftOutAction = 'attachments_left_out';

/// The status line for [leftOut], the names (empty where there is none) of the
/// attachments the request for the next answer of [messages] leaves out; null
/// when an earlier answer of theirs has said so of each. A long chat leaves
/// the same ones out of every later request, and says it once.
ChatStatusUpdate? attachmentsLeftOutStatus(
  Iterable<String> leftOut, {
  required Iterable<ChatMessage> messages,
  required CoreStrings words,
}) {
  final told = [
    for (final message in messages)
      for (final status in message.statusHistory)
        if (status.action == kAttachmentsLeftOutAction)
          for (final item in status.items) item.title ?? '',
  ];
  final names = [
    for (final name in leftOut)
      if (!told.remove(name)) name,
  ];
  if (names.isEmpty) return null;
  return ChatStatusUpdate(
    action: kAttachmentsLeftOutAction,
    description: switch (names) {
      [final name] when name.isNotEmpty => words.attachmentLeftOut(name),
      _ => words.attachmentsLeftOut(names.length),
    },
    done: true,
    items: [for (final name in names) ChatStatusItem(title: name)],
  );
}

/// [answer] with [status], once, or as it is without one.
ChatMessage withAttachmentsLeftOut(
  ChatMessage answer,
  ChatStatusUpdate? status,
) => status == null || answer.statusHistory.contains(status)
    ? answer
    : answer.copyWith(statusHistory: [...answer.statusHistory, status]);
