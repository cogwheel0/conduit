import 'package:freezed_annotation/freezed_annotation.dart';

import 'chats.dart';

part 'messages.freezed.dart';
part 'messages.g.dart';

/// Params for `messages.delete`.
///
/// Open WebUI deletes a message with its direct children (the answers to a
/// question) and gives their children to its parent; the core does the same
/// to the transcript.
@freezed
abstract class DeleteMessages with _$DeleteMessages {
  const factory DeleteMessages({
    required String chatId,
    required List<String> messageIds,

    /// Only counts what would go, for the confirmation, and deletes nothing.
    @Default(false) bool dryRun,
  }) = _DeleteMessages;

  factory DeleteMessages.fromJson(Map<String, dynamic> json) =>
      _$DeleteMessagesFromJson(json);
}

/// Reply to `messages.delete`.
@freezed
abstract class MessagesDeleted with _$MessagesDeleted {
  const factory MessagesDeleted({
    /// How many messages the delete removes (or removed).
    required int count,

    /// The chat afterwards; null for a dry run. Always on the wire.
    @JsonKey(includeIfNull: true) ChatDetail? chat,
  }) = _MessagesDeleted;

  factory MessagesDeleted.fromJson(Map<String, dynamic> json) =>
      _$MessagesDeletedFromJson(json);
}

/// Params for `messages.editAnswer`: Save, or Save as Copy, on an answer
/// edited in place, as Open WebUI's response editor saves it. Only the
/// account's own stored Open WebUI chat ([ChatAbilities.branch]), and not
/// while it answers.
@freezed
abstract class EditAnswer with _$EditAnswer {
  const factory EditAnswer({
    required String chatId,

    /// The answer edited: the one the window shows (a version's id while
    /// another version is shown).
    required String messageId,

    /// Its new text, markdown. Reasoning it showed is kept.
    required String text,

    /// Save as Copy: the text becomes another version of the answer, shown
    /// now, and the answer stays as it was.
    @Default(false) bool asCopy,
  }) = _EditAnswer;

  factory EditAnswer.fromJson(Map<String, dynamic> json) =>
      _$EditAnswerFromJson(json);
}

/// One answer of a chat: params for `messages.answerText` (which answer an
/// edit opens on), `turns.unrate` and `turns.feedback`.
@freezed
abstract class AnswerRef with _$AnswerRef {
  const factory AnswerRef({
    required String chatId,

    /// The answer edited: the one the window shows (a version's id while
    /// another version is shown).
    required String messageId,
  }) = _AnswerRef;

  factory AnswerRef.fromJson(Map<String, dynamic> json) =>
      _$AnswerRefFromJson(json);
}

/// Reply to `messages.answerText`: the words an edit of the answer starts
/// from, exactly as stored (not [MessageBlockDto.markdown], which is written
/// for display). Saved unchanged, they change nothing.
@freezed
abstract class AnswerText with _$AnswerText {
  const factory AnswerText({
    /// Null when the answer's words are split around tool calls, which are
    /// edited on the web. Always on the wire.
    @JsonKey(includeIfNull: true) String? text,
  }) = _AnswerText;

  factory AnswerText.fromJson(Map<String, dynamic> json) =>
      _$AnswerTextFromJson(json);
}

/// Params for `messages.copyText`: what a page copies or shares as one
/// thing.
@freezed
abstract class MessageCopyRef with _$MessageCopyRef {
  const factory MessageCopyRef({
    required String chatId,

    /// One message, or a grouped response's answers in the order they are
    /// drawn.
    required List<String> messageIds,

    /// The version shown in place of the one answer [messageIds] names: an
    /// index into its [ChatMessageDto.versions] as `chats.get` lists them
    /// (a saved version may carry the answer's own id). Null for the answer
    /// itself.
    int? version,

    /// An answer's thinking too, each stretch of it a quote where it stands
    /// (Copy with Thinking).
    @Default(false) bool withThinking,
  }) = _MessageCopyRef;

  factory MessageCopyRef.fromJson(Map<String, dynamic> json) =>
      _$MessageCopyRefFromJson(json);
}

/// Reply to `messages.copyText`: the text Copy and Share give, read from the
/// transcript `chats.get` answers with. A question's words as typed; an
/// answer's, or a grouped response's joined, cleaned for the clipboard (no
/// tool calls, and no reasoning unless [MessageCopyRef.withThinking] asks for
/// it; entities decoded). Empty when nothing is left.
@freezed
abstract class MessageCopyText with _$MessageCopyText {
  const factory MessageCopyText({required String text}) = _MessageCopyText;

  factory MessageCopyText.fromJson(Map<String, dynamic> json) =>
      _$MessageCopyTextFromJson(json);
}

/// Params for `messages.addPair`: Generate Message Pair, Open WebUI's
/// ⌘⇧↩. [text] becomes a message after the one shown last, with an empty
/// answer to it from [model], and no model is asked; the answer is then
/// edited by hand. The account's own stored Open WebUI chat only.
@freezed
abstract class AddMessagePair with _$AddMessagePair {
  const factory AddMessagePair({
    required String chatId,
    required String text,

    /// The model the answer is put down to: the composer's.
    required String model,
  }) = _AddMessagePair;

  factory AddMessagePair.fromJson(Map<String, dynamic> json) =>
      _$AddMessagePairFromJson(json);
}

/// Reply to `messages.addPair`.
@freezed
abstract class MessagePairAdded with _$MessagePairAdded {
  const factory MessagePairAdded({
    required String questionId,

    /// The empty answer, for the window to open for editing.
    required String answerId,

    /// The chat afterwards. Always on the wire.
    @JsonKey(includeIfNull: true) ChatDetail? chat,
  }) = _MessagePairAdded;

  factory MessagePairAdded.fromJson(Map<String, dynamic> json) =>
      _$MessagePairAddedFromJson(json);
}

/// Params for `turns.merge`: Merge Responses (mixture of agents) on a
/// Compare Models answer.
@freezed
abstract class MergeTurn with _$MergeTurn {
  const factory MergeTurn({
    required String chatId,

    /// The transcript message the answers belong to.
    required String messageId,

    /// The answer the merge is saved on: the one the window shows.
    required String targetId,

    /// The answers merged, two or more, in column order.
    @Default(<String>[]) List<String> sourceIds,

    /// Stops the merge running in this chat; what arrived is kept.
    @Default(false) bool stop,
  }) = _MergeTurn;

  factory MergeTurn.fromJson(Map<String, dynamic> json) =>
      _$MergeTurnFromJson(json);
}

/// Reply to `turns.merge`: the merge has started (or, for a stop, was asked
/// to end). Its text arrives as `messages.merge`.
@freezed
abstract class MergeStarted with _$MergeStarted {
  const factory MergeStarted({required String targetId}) = _MergeStarted;

  factory MergeStarted.fromJson(Map<String, dynamic> json) =>
      _$MergeStartedFromJson(json);
}

/// Payload of `messages.merge`, scoped to the chat: the merged response so
/// far. The whole text each time, coalesced like `turn.delta`.
@freezed
abstract class MergeProgress with _$MergeProgress {
  const factory MergeProgress({
    required String chatId,
    required String messageId,
    required String targetId,
    @Default('') String text,

    /// False once it has ended, whichever way.
    @Default(true) bool running,

    /// Why it ended without a merge: `unavailable` (the server has no
    /// merge), `notMergeable`, `ownerChanged`, `failed`. Absent on success
    /// and while running.
    String? error,
  }) = _MergeProgress;

  factory MergeProgress.fromJson(Map<String, dynamic> json) =>
      _$MergeProgressFromJson(json);
}
