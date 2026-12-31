import 'package:freezed_annotation/freezed_annotation.dart';

import 'blocks.dart';
import 'chats.dart';
import 'composer.dart';
import 'handshake.dart' show ConduitFeatures;

part 'turns.freezed.dart';
part 'turns.g.dart';

/// Params for `turns.send`.
@freezed
abstract class SendTurn with _$SendTurn {
  const factory SendTurn({
    /// Null starts a new conversation. The daemon assigns the id and reports
    /// it in [SendTurnAccepted], so the renderer never invents one -- a
    /// client-side id would have to be reconciled against the server's, which
    /// is what `route.remap` exists to clean up after.
    String? chatId,

    /// Null lets the daemon choose -- the account's selected model, or the
    /// first the server offers. The renderer should not have to fetch a model
    /// list before it can send its first message, and the daemon already
    /// knows which model this account last used.
    String? model,
    required String text,
    @Default(<String>[]) List<String> toolIds,

    /// Knowledge bases to draw on, chosen with `#`. With [context], refused
    /// (`rpc.unsupported`, `contextNotOffered`) before anything is written
    /// when the model takes no context (`ComposerOptions.context`).
    @Default(<KnowledgeSummary>[]) List<KnowledgeSummary> knowledge,
    @Default(false) bool webSearch,
    @Default(false) bool imageGeneration,
    @Default(false) bool codeInterpreter,

    /// Ids of files already uploaded through `/upload`, or, for a turn to
    /// a Hermes gateway, held through `/hermes-files`. A Hermes turn may be
    /// files alone, with an empty [text].
    @Default(<String>[]) List<String> fileIds,

    /// Web pages, YouTube transcripts, notes and knowledge files (`#`, the
    /// + menu's Web Page): the core's context attachments.
    ///
    /// Refused as [knowledge] is for a model that takes none.
    @Default(<ContextAttachmentDto>[]) List<ContextAttachmentDto> context,

    /// `@` users and channels and `$` skills in [text], which the daemon
    /// writes in Open WebUI's wire format for a model on its server. Any other
    /// is sent [text] as it is.
    @Default(<ComposerMentionDto>[]) List<ComposerMentionDto> mentions,

    /// Open WebUI toggle filters chosen in the + menu.
    @Default(<String>[]) List<String> filterIds,

    /// "Compare Models": the two models to answer side by side. Empty for an
    /// ordinary turn; [model] is then ignored. With [shownTray], every model
    /// gets the tray's files and context.
    @Default(<String>[]) List<String> compareModels,

    /// Start a conversation the server never stores.
    ///
    /// Only meaningful with no [chatId]. The daemon assigns a `local:` id,
    /// which Open WebUI declines to persist, and keeps the transcript in
    /// memory for as long as it runs. It never reaches the sidebar, the
    /// database or another device.
    @Default(false) bool temporary,

    /// A new chat made in this folder ("New Chat in Folder"), so the
    /// folder's system prompt and knowledge apply from its first answer.
    String? folderId,

    /// A new chat's own settings (`chatSettings.*` keeps them for the
    /// window until the chat exists): its system prompt and parameters.
    Map<String, dynamic>? chatParams,

    /// Send in the app's open chat (`chats.open`), the one the phone's own
    /// interface shows: [chatId] is that chat's id, or null while it is a
    /// new chat. Refused (`rpc.unsupported`) by a host with no such chat,
    /// such as the desktop's daemon; refused (`conflict`) once another chat
    /// is open.
    @Default(false) bool openChat,

    /// With [openChat]: what the message takes from the app composer's tray,
    /// as the page showed it: the key of each finished file and each context
    /// attachment (the core's `composerTrayFileKey` and
    /// `composerTrayContextKey`). They leave the tray once the message is
    /// admitted; a file still uploading is not named, and stays. Refused
    /// (`conflict`), writing nothing, when the tray no longer matches, as
    /// checked again when the send takes it: `trayChanged` (a named item is
    /// gone, or one ready to send is not named), `trayNotReady` (a named file
    /// has not finished uploading), `hermesFiles` (Hermes files outside a
    /// Hermes chat); `rpc.unsupported` with `contextNotOffered` when context
    /// goes to a model that takes none: a Hermes agent, a LibreChat model or
    /// a Direct connection on the device. Null keeps the rule without it: a
    /// send in the open chat is refused (`composerHolds`) while the tray
    /// holds anything.
    /// Not with [fileIds], [context], [knowledge] or [followUp], nor
    /// without [openChat] (`invalidParams`).
    List<String>? shownTray,

    /// With [openChat]: a suggested follow-up tapped, sent as the app's own
    /// follow-up is. It takes nothing from the app composer's tray: its files
    /// and context attachments stay there for the next message, so it is not
    /// refused (`composerHolds`) for them. Not with [shownTray], [fileIds],
    /// [context], [knowledge] or [compareModels], nor without [openChat]
    /// (`invalidParams`).
    @Default(false) bool followUp,

    /// The windows' message box sends what it holds: the draft stored for it
    /// (`drafts.get`), words and files, goes with the message. False for
    /// what is sent from elsewhere, such as a suggestion or Quick Ask: that
    /// draft stays as it is.
    @Default(false) bool fromDraft,

    /// The model picked by hand in the message box this message comes from,
    /// where it starts a chat: that chat goes on with it, whatever model this one
    /// message, or its comparison, goes to. Empty when none was picked in that
    /// box, as in Quick Ask or on a folder's page: a pick that waits in New Chat
    /// stays there. Null for a caller that doesn't say: New Chat's pick goes to
    /// the chat.
    String? picked,

    /// In a temporary chat, a turn on a model that runs elsewhere than the one
    /// asked last is refused (`conflict`, `earlierMessagesNotSent`), writing
    /// nothing: everything said in the chat would go to the account's server, or
    /// to that Direct connection, Private Cloud Compute or Hermes, which has not
    /// been sent it. Not on Apple's on-device model, which sends nothing. The
    /// refusal's args are what to ask the person: `server`, the name of the
    /// account's server or of the connection; `serverHost`, where another one or
    /// the model has that name too; `model`; `documents`, where the chat has some,
    /// whose text stays on this device; `documentsSent`, where their text goes
    /// along;
    /// `hermesKeeps`, where Hermes answers, which keeps the question and the
    /// answer in a session of its own until somebody deletes it there;
    /// `staysHere`, where nothing said before goes along and that is all there is
    /// to ask, once in a chat; and `onlyTemporary`, where every chat of the
    /// account is temporary.
    ///
    /// After a yes, the same message with this set to the refusal's
    /// `agreement`. On a model of the account's the chat goes on as another
    /// temporary chat, the account's: `route.remap` names it, as does the answer.
    /// A yes holds for the chat as it was then: one that has changed is refused
    /// again.
    String? earlierMessages,
  }) = _SendTurn;

  factory SendTurn.fromJson(Map<String, dynamic> json) =>
      _$SendTurnFromJson(json);
}

/// Reply to `turns.send`.
///
/// The call returns as soon as the message will not be lost: the server has
/// accepted the request, or the message is stored on this device and goes by
/// itself later (offline, or once the account signs in again). The words are
/// the chat's from then on, not to be put back to send. The answer arrives as
/// `turn.delta` events. Blocking until completion would
/// make a two-minute reply a two-minute RPC, and lose every token that
/// arrived before it.
@freezed
abstract class SendTurnAccepted with _$SendTurnAccepted {
  const factory SendTurnAccepted({
    required String chatId,

    /// The message the user just sent, as persisted.
    required String userMessageId,

    /// The placeholder the deltas will fill in.
    required String assistantMessageId,
  }) = _SendTurnAccepted;

  factory SendTurnAccepted.fromJson(Map<String, dynamic> json) =>
      _$SendTurnAcceptedFromJson(json);
}

/// Params for `turns.continue`: Continue Response, the model keeps writing
/// [messageId], the chat's last answer, in that same message (Open WebUI's).
@freezed
abstract class ContinueTurn with _$ContinueTurn {
  const factory ContinueTurn({
    required String chatId,
    required String messageId,
  }) = _ContinueTurn;

  factory ContinueTurn.fromJson(Map<String, dynamic> json) =>
      _$ContinueTurnFromJson(json);
}

/// Params for `turns.regenerate`.
///
/// Addresses the *assistant* message being replaced, not the user message
/// that prompted it. That is the one the user is looking at and the one the
/// button sits under, and it is unambiguous -- a user message may have
/// several answers already, and naming it would not say which to redo.
@freezed
abstract class RegenerateTurn with _$RegenerateTurn {
  const factory RegenerateTurn({
    required String chatId,
    required String messageId,

    /// Null runs on the model the chat has selected now, as a send that
    /// names none does. Passing one is how "try this again with a better
    /// model" works.
    String? model,

    /// Retry Without Reasoning Effort: the reasoning effort the chat saved
    /// and the picker's pick for the model are set back to automatic first,
    /// so the retry sends none.
    @Default(false) bool withoutReasoningEffort,

    /// The composer's switches and tools as the turn goes out. Null keeps
    /// what the chat has, as a caller that names none gets.
    bool? webSearch,
    bool? imageGeneration,
    bool? codeInterpreter,
    List<String>? toolIds,

    /// As [SendTurn.earlierMessages]: the same refusal, the same question, and
    /// the yes to it.
    String? earlierMessages,
  }) = _RegenerateTurn;

  factory RegenerateTurn.fromJson(Map<String, dynamic> json) =>
      _$RegenerateTurnFromJson(json);
}

/// Params for `turns.rate`: a thumb up or down on an answer.
@freezed
abstract class RateTurn with _$RateTurn {
  const factory RateTurn({
    required String chatId,

    /// The assistant message being rated.
    required String messageId,

    /// 1 for up, -1 for down. Taken off with `turns.unrate`.
    required int rating,

    /// What the rating sheet says with the thumb, replacing what was said
    /// before; null keeps it, or clears it when the thumb changed (as Open
    /// WebUI's client does).
    RatingDetailsDto? details,
  }) = _RateTurn;

  factory RateTurn.fromJson(Map<String, dynamic> json) =>
      _$RateTurnFromJson(json);
}

/// What a rating says beyond the thumb (Open WebUI's rating panel).
@freezed
abstract class RatingDetailsDto with _$RatingDetailsDto {
  const factory RatingDetailsDto({
    /// 1 to 10: 6 to 10 with a thumb up, 1 to 5 with a thumb down.
    int? score,

    /// Open WebUI's reason key: `accurate_information`,
    /// `followed_instructions_perfectly`, `showcased_creativity`,
    /// `positive_attitude`, `attention_to_detail`, `thorough_explanation`
    /// (up); `dont_like_the_style`, `too_verbose`, `not_helpful`,
    /// `not_factually_correct`, `didnt_fully_follow_instructions`,
    /// `refused_when_it_shouldnt_have`, `being_lazy` (down); `other`.
    String? reason,
    String? comment,
  }) = _RatingDetailsDto;

  factory RatingDetailsDto.fromJson(Map<String, dynamic> json) =>
      _$RatingDetailsDtoFromJson(json);
}

/// Reply to `turns.feedback`: an answer's rating as the server holds it.
@freezed
abstract class TurnFeedback with _$TurnFeedback {
  const factory TurnFeedback({
    /// 1 up, -1 down, null unrated.
    int? rating,
    @Default(RatingDetailsDto()) RatingDetailsDto details,
  }) = _TurnFeedback;

  factory TurnFeedback.fromJson(Map<String, dynamic> json) =>
      _$TurnFeedbackFromJson(json);
}

/// Params for `turns.edit`.
///
/// Sends a replacement for one of the user's messages and answers it. On
/// the server this is a branch, not an overwrite: the new question becomes
/// a sibling of the old one, and the old question and everything after it
/// stay in the history. Editing a question to ask it better should never
/// cost the answer to the original.
@freezed
abstract class EditTurn with _$EditTurn {
  const factory EditTurn({
    required String chatId,

    /// The user message being replaced.
    required String messageId,
    required String text,
    String? model,

    /// The composer's switches and tools as the turn goes out. Null keeps
    /// what the chat has, as a caller that names none gets.
    bool? webSearch,
    bool? imageGeneration,
    bool? codeInterpreter,
    List<String>? toolIds,
  }) = _EditTurn;

  factory EditTurn.fromJson(Map<String, dynamic> json) =>
      _$EditTurnFromJson(json);
}

/// Payload of `turn.started`.
@freezed
abstract class TurnStarted with _$TurnStarted {
  const factory TurnStarted({
    required String chatId,
    required String messageId,
    required String model,

    /// A Compare Models turn: the other models' answers, written at the same
    /// time under their own ids (their `turn.delta` and `turn.blocks` name
    /// them). Empty for an ordinary turn.
    @Default(<String>[]) List<String> companionIds,

    /// The answers of these already over, told to a window that comes while
    /// the others are still written: it did not wait for them.
    @Default(<String>[]) List<String> over,

    /// The name each of its answers shows, by id, as
    /// `AnswerPresentationDto.displayName`: once stored, it is the same.
    @Default(<String, String>{}) Map<String, String> displayNames,

    /// A message queued here (Hermes's Send Next), whose turn Hermes began by itself:
    /// a page shows it as one that is sent. False for another device's.
    @Default(false) bool queuedHere,
  }) = _TurnStarted;

  factory TurnStarted.fromJson(Map<String, dynamic> json) =>
      _$TurnStartedFromJson(json);
}

/// What a session that asked for [ConduitFeatures.turnDeltaAppend] is sent
/// in place of a whole text: the text continues at [offset] with [text].
///
/// Offsets count UTF-16 code units (Dart's `String.length`, Swift's `utf16`).
/// Without [held], [offset] is exactly what the client holds for that
/// answer, or 0, which replaces everything held. A cut never falls inside a
/// surrogate pair.
@freezed
abstract class TextAppend with _$TextAppend {
  const factory TextAppend({
    required int offset,
    required String text,

    /// Set when what follows [offset] changed (a parser closing a code fence
    /// it has not seen closed yet, a rewritten tail): exactly what the client
    /// holds, of which it keeps the first [offset].
    int? held,
  }) = _TextAppend;

  factory TextAppend.fromJson(Map<String, dynamic> json) =>
      _$TextAppendFromJson(json);
}

/// What a session that asked for [ConduitFeatures.turnDeltaAppend] is sent
/// in place of a whole block list ([TurnBlocks.change]).
///
/// The client keeps the first [from] blocks it holds and drops the rest.
/// With [grow], block [from] is the `text` block it held there, its
/// `markdown` continued as [TextAppend] says. Then [blocks] follow. [from]
/// 0 without [grow] replaces everything held.
@freezed
abstract class BlocksChange with _$BlocksChange {
  const factory BlocksChange({
    required int from,
    TextAppend? grow,
    @Default(<MessageBlockDto>[]) List<MessageBlockDto> blocks,
  }) = _BlocksChange;

  factory BlocksChange.fromJson(Map<String, dynamic> json) =>
      _$BlocksChangeFromJson(json);
}

/// Payload of `turn.delta`.
///
/// Coalesced by the daemon to at most 60 Hz. [text] is the *whole* content so
/// far rather than the increment: a renderer that missed a frame would
/// otherwise have to ask for a resync, and the string is cheap next to the
/// markdown parse that follows it.
///
/// A session that asked for [ConduitFeatures.turnDeltaAppend] gets [append]
/// on every frame instead, and [text] empty.
@freezed
abstract class TurnDelta with _$TurnDelta {
  const factory TurnDelta({
    required String chatId,
    required String messageId,
    required String text,

    /// Reasoning content, when the model emits it separately.
    String? reasoning,

    /// Only for a session that asked for [ConduitFeatures.turnDeltaAppend].
    TextAppend? append,
  }) = _TurnDelta;

  factory TurnDelta.fromJson(Map<String, dynamic> json) =>
      _$TurnDeltaFromJson(json);
}

/// Payload of `turn.blocks`: the answer so far, parsed.
///
/// Sent beside every `turn.delta`, coalesced the same way, and whenever
/// something besides the text changes (a status, a code execution, the
/// sources), plus once more, complete, as the answer finishes. Each one is
/// the whole answer, not a change to the last: a window that missed one
/// loses nothing, and a full snapshot of a long answer costs a fraction of
/// a frame to decode.
@freezed
abstract class TurnBlocks with _$TurnBlocks {
  const factory TurnBlocks({
    required String chatId,
    required String messageId,

    /// The answer's blocks, in order (see [MessageBlockKind]).
    @Default(<MessageBlockDto>[]) List<MessageBlockDto> blocks,

    /// The answer's artifacts so far ([ChatMessageDto.artifacts]): a block
    /// counts once its closing fence has come.
    @Default(<ArtifactDto>[]) List<ArtifactDto> artifacts,

    /// The chat's task checklist as the turn left it ([ChatDetail.tasks]);
    /// null when the turn has not touched it.
    List<ChatTaskDto>? tasks,

    /// Its links, as [ChatMessageDto.openWebUiLinks]; null when the answer
    /// can't be read any more: what was said before stands.
    bool? openWebUiLinks,

    /// Only for a session that asked for [ConduitFeatures.turnDeltaAppend],
    /// on every frame, with [blocks] empty. [artifacts] and [tasks] stay
    /// whole.
    BlocksChange? change,
  }) = _TurnBlocks;

  factory TurnBlocks.fromJson(Map<String, dynamic> json) =>
      _$TurnBlocksFromJson(json);
}

/// Payload of `turn.finished`: an answer ended, in whichever chat.
///
/// Unscoped, so every window hears it whether or not it shows the chat:
/// what an "answer ready" notification needs. The scoped `turn.completed`
/// and `turn.failed` carry the details.
@freezed
abstract class TurnFinished with _$TurnFinished {
  const factory TurnFinished({
    required String chatId,
    required String messageId,

    /// Whether it ended with an answer. A stopped answer counts: the user
    /// asked for it to end.
    required bool ok,

    /// Why it failed (a `ConduitErrorCodes` value); absent when [ok].
    String? code,

    /// The answer did not go out: its request waits in the outbox (sent
    /// while offline) and the chat's stored copy shows it queued. Nothing
    /// is ready yet, so no "answer ready"; when it goes out, its own
    /// `turn.*` events follow. [ok] stays true: nothing failed.
    @Default(false) bool queued,

    /// The server holds the question until a reply still running in the
    /// chat ends (Open WebUI 0.13.4), and answers it then under new ids:
    /// [messageId] is gone, and the chat's stored copy shows the question
    /// waiting ([ChatMessageDto.held]) until `chats.changed` brings the
    /// answer. Nothing is ready yet, so no "answer ready"; [ok] stays true.
    @Default(false) bool held,

    /// It was stopped before anything of it came: there is no answer to tell
    /// of, so no "answer ready"; [ok] stays true. Where its request had not
    /// left either, [messageId] is gone and the chat's stored copy ends with
    /// the question.
    @Default(false) bool stoppedEmpty,
  }) = _TurnFinished;

  factory TurnFinished.fromJson(Map<String, dynamic> json) =>
      _$TurnFinishedFromJson(json);
}

/// Payload of `turn.completed`: one answer ended. Each answer of a Compare
/// Models turn has its own, or its `turn.failed`, as it ends, the first one
/// too; the turn runs on until `turn.finished`.
@freezed
abstract class TurnCompleted with _$TurnCompleted {
  const factory TurnCompleted({
    required String chatId,
    required String messageId,
    required String text,
    String? reasoning,

    /// Token counts, when the server reported them.
    Map<String, int>? usage,
  }) = _TurnCompleted;

  factory TurnCompleted.fromJson(Map<String, dynamic> json) =>
      _$TurnCompletedFromJson(json);
}

/// Payload of `turn.failed`: one answer failed, as [TurnCompleted].
@freezed
abstract class TurnFailed with _$TurnFailed {
  const factory TurnFailed({
    required String chatId,
    required String messageId,
    required String code,
    @Default(<String, String>{}) Map<String, String> args,

    /// Whatever had already streamed before the failure. Kept rather than
    /// discarded: a partial answer plus an error is more useful than an
    /// error alone, and it is what the user already watched arrive.
    @Default('') String partialText,
  }) = _TurnFailed;

  factory TurnFailed.fromJson(Map<String, dynamic> json) =>
      _$TurnFailedFromJson(json);
}

/// Params for `turns.stop`.
@freezed
abstract class StopTurn with _$StopTurn {
  const factory StopTurn({
    required String chatId,

    /// One answer of a Compare Models turn to stop, leaving the others
    /// running (offered where [ChatAbilities.stopAnswer] says); null stops
    /// everything the chat is generating.
    String? messageId,
  }) = _StopTurn;

  factory StopTurn.fromJson(Map<String, dynamic> json) =>
      _$StopTurnFromJson(json);
}

/// Reply to `turns.rate`.
@freezed
abstract class RatedResult with _$RatedResult {
  const factory RatedResult({required bool rated}) = _RatedResult;

  factory RatedResult.fromJson(Map<String, dynamic> json) =>
      _$RatedResultFromJson(json);
}

/// Reply to `turns.stop`.
@freezed
abstract class StoppedResult with _$StoppedResult {
  const factory StoppedResult({required bool stopped}) = _StoppedResult;

  factory StoppedResult.fromJson(Map<String, dynamic> json) =>
      _$StoppedResultFromJson(json);
}

/// Params for `turns.steer`: a message typed while Hermes is working.
@freezed
abstract class SteerTurn with _$SteerTurn {
  const factory SteerTurn({
    required String chatId,
    required String text,
    @Default(<ComposerMentionDto>[]) List<ComposerMentionDto> mentions,

    /// True steers the running turn; false sends the text as the next
    /// message, after it (the core's `HermesBusyTurnAction`).
    @Default(true) bool steer,

    /// Redirects the running turn instead: it changes course to the text,
    /// keeping the work done so far ([ComposerOptions.redirect]).
    @Default(false) bool redirect,
  }) = _SteerTurn;

  factory SteerTurn.fromJson(Map<String, dynamic> json) =>
      _$SteerTurnFromJson(json);
}

/// Reply to `turns.steer`.
@freezed
abstract class SteerResult with _$SteerResult {
  const factory SteerResult({
    /// Hermes took the message.
    required bool accepted,

    /// Hermes did not say whether the turn saw the steer: the composer keeps
    /// the text and says so, without sending it again.
    @Default(false) bool uncertain,
  }) = _SteerResult;

  factory SteerResult.fromJson(Map<String, dynamic> json) =>
      _$SteerResultFromJson(json);
}

/// Reply to `turns.retryQueued`.
@freezed
abstract class RetryQueuedResult with _$RetryQueuedResult {
  const factory RetryQueuedResult({
    /// With [QueuedTurnRef.withoutReasoningEffort]: the picker's effort for
    /// the answer's model and the chat's saved one are back to Automatic.
    /// False says one may still go with later messages (the answer itself
    /// goes without one either way): the window says so.
    @Default(true) bool effortCleared,
  }) = _RetryQueuedResult;

  factory RetryQueuedResult.fromJson(Map<String, dynamic> json) =>
      _$RetryQueuedResultFromJson(json);
}

/// Params for `turns.retryQueued` and `turns.removeQueued`: the queued
/// answer [messageId] in [chatId] ([ChatMessageDto.queued]).
@freezed
abstract class QueuedTurnRef with _$QueuedTurnRef {
  const factory QueuedTurnRef({
    required String chatId,
    required String messageId,

    /// `turns.retryQueued` only: send it again without the reasoning
    /// effort the provider refused, clearing the picker's and the chat's
    /// first ([RetryQueuedResult.effortCleared]).
    @Default(false) bool withoutReasoningEffort,
  }) = _QueuedTurnRef;

  factory QueuedTurnRef.fromJson(Map<String, dynamic> json) =>
      _$QueuedTurnRefFromJson(json);
}
