import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageByIdProvider;
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// [message] as its row shows it in the answer of the messages [answerIds].
ChatMessage partOfAnswer(
  WidgetRef ref,
  ChatMessage message,
  List<String> answerIds,
) {
  final parts = <ChatMessage>[
    for (final id in answerIds)
      if (id == message.id)
        message
      else
        ?ref.watch(chatMessageByIdProvider(id)),
  ];
  final index = parts.indexWhere((part) => identical(part, message));
  return index < 0 ? message : answerPartsAsShown(parts)[index];
}

/// What the tools of each message of an answer report: of [message] alone where
/// [answerIds] is null.
List<List<ChatStatusUpdate>> toolsOfAnswer(
  WidgetRef ref,
  ChatMessage message,
  List<String>? answerIds,
) => answerIds == null
    ? [message.statusHistory]
    : [
        for (final id in answerIds)
          ?ref.watch(
            chatMessageByIdProvider(id).select((row) => row?.statusHistory),
          ),
      ];
