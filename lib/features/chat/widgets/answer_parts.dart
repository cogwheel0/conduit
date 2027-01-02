import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageByIdProvider;
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_thoughts_shown.dart'
    show activeHermesThoughtsShownProvider;
import 'package:conduit_core/features/hermes/services/hermes_answer_pieces.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:flutter/foundation.dart' show immutable, listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'answer_steps.dart';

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

final _piecesMakerProvider = Provider.autoDispose
    .family<HermesAnswerPieces, _AnswerIds>((_, _) => HermesAnswerPieces());

/// The texts of each message of a Hermes answer, by id. One can need what
/// another says ([HermesAnswerPiece.brought]).
final _answerTextsProvider = Provider.autoDispose
    .family<Map<String, AnswerText>, _AnswerIds>((ref, answer) {
      final parts = ref.watch(_answerPartsProvider(answer));
      final texts = ref
          .watch(_piecesMakerProvider(answer))
          .of(
            [...parts.values],
            chatId: ref.watch(
              activeConversationProvider.select((chat) => chat?.id),
            ),
            shown: ref.watch(activeHermesThoughtsShownProvider),
          );
      return {
        for (final (index, id) in parts.keys.indexed)
          id: AnswerText.inSteps(texts[index]),
      };
    });

/// Message [id]'s texts in the answer of the messages [answerIds].
AnswerText? textOfPart(WidgetRef ref, String id, List<String> answerIds) =>
    ref.read(_answerTextsProvider(_AnswerIds(answerIds)))[id];

/// Tells [changed] when they are others.
void listenToTextOfPart(
  WidgetRef ref,
  String id,
  List<String> answerIds,
  void Function() changed,
) => ref.listen(
  _answerTextsProvider(_AnswerIds(answerIds)).select((texts) => texts[id]),
  (_, _) => changed(),
);

/// The Markdown of each step that [message]'s row draws, to prepare it ahead.
/// Null where it is drawn as one text.
List<String>? stepsToDraw(
  WidgetRef ref,
  ChatMessage message,
  List<String> answerIds,
) {
  final chatId = ref.read(activeConversationProvider)?.id;
  if (message.role != 'assistant' || !HermesAnswerPieces.cuts(chatId)) {
    return null;
  }
  final steps = answerIds.length > 1
      ? textOfPart(ref, message.id, answerIds)?.steps
      : HermesAnswerPieces()
            .of(
              [message],
              chatId: chatId,
              shown: ref.read(activeHermesThoughtsShownProvider),
            )
            .single;
  return steps == null ? null : [for (final step in steps) step.source()];
}

/// The messages of an answer before [id], as their rows show them.
List<ChatMessage> partsBefore(
  WidgetRef ref,
  String id,
  List<String> answerIds,
) => answerIds.length < 2
    ? const []
    : [
        ...ref
            .read(_answerPartsProvider(_AnswerIds(answerIds)))
            .values
            .takeWhile((part) => part.id != id),
      ];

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
