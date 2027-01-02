import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageByIdProvider;
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/foundation.dart' show immutable, listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The messages of one answer, by what they are.
@immutable
final class _AnswerIds {
  const _AnswerIds(this.ids);

  final List<String> ids;

  @override
  bool operator ==(Object other) =>
      other is _AnswerIds && listEquals(other.ids, ids);

  @override
  int get hashCode => Object.hashAll(ids);
}

/// The parts of an answer as their rows show them, by id: put together once for
/// all its rows, which can be hundreds.
final _answerPartsProvider = Provider.autoDispose
    .family<Map<String, ChatMessage>, _AnswerIds>((ref, answer) {
      final parts = <ChatMessage>[
        for (final id in answer.ids) ?ref.watch(chatMessageByIdProvider(id)),
      ];
      return {for (final part in answerPartsAsShown(parts)) part.id: part};
    });

/// [message] as its row shows it in the answer of the messages [answerIds].
ChatMessage partOfAnswer(
  WidgetRef ref,
  ChatMessage message,
  List<String> answerIds,
) => answerIds.length < 2
    ? message
    : ref.watch(
            _answerPartsProvider(_AnswerIds(answerIds))
                .select((parts) => parts[message.id]),
          ) ??
          message;

/// The same, for what is read and not drawn.
ChatMessage readPartOfAnswer(
  WidgetRef ref,
  ChatMessage message,
  List<String> answerIds,
) => answerIds.length < 2
    ? message
    : ref.read(_answerPartsProvider(_AnswerIds(answerIds)))[message.id] ??
          message;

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
