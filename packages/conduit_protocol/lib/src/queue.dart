import 'package:freezed_annotation/freezed_annotation.dart';

import 'chats.dart';
import 'composer.dart';

part 'queue.freezed.dart';
part 'queue.g.dart';

/// Names a composer's draft: a stored chat's, a new chat's (in a folder, or
/// none), or a channel's. Params for `drafts.get`.
@freezed
abstract class DraftRef with _$DraftRef {
  const factory DraftRef({
    /// Null for a chat not started yet.
    String? chatId,

    /// A new chat's folder ("New Chat in Folder"); ignored with a [chatId].
    String? folderId,

    /// A channel's message box, and no chat's.
    String? channelId,

    /// The box of the thread of this message in [channelId].
    String? threadId,

    /// Of a channel: the account it is in. Refused (`auth.sessionExpired`) once
    /// another one is in use.
    String? account,
  }) = _DraftRef;

  factory DraftRef.fromJson(Map<String, dynamic> json) =>
      _$DraftRefFromJson(json);
}

/// Params for `drafts.save`: what the composer holds now. What is null stays
/// as it is stored, but for [DraftSave.mentions]
/// and [DraftSave.answers], which go with the text.
@freezed
abstract class DraftSave with _$DraftSave {
  const factory DraftSave({
    String? chatId,
    String? folderId,

    /// Empty: the draft has no words.
    String? text,

    /// What was picked in [text] (`@`, `$`). It is written with that: null beside a
    /// text clears what was stored, and without one it is not looked at. One counts
    /// only while its name stands at its place.
    List<ComposerMentionDto>? mentions,

    /// All that the message holds beside its words, in order.
    List<DraftItemDto>? items,

    /// The id of the model that somebody picked for this new chat, by hand, by a
    /// handoff or a link; empty where nobody did, on whatever model it stands.
    /// Without [text] and [items] it is picked now: the one listed under that id.
    /// With them it only goes along: one the draft has under that id already stays
    /// the one it was, also while another service lists the id. Null leaves the
    /// draft's as it is, as for words for two models that met.
    String? model,

    /// The account that had the chats as it was written, of either server:
    /// refused (`auth.sessionExpired`) once another one has them.
    String? account,

    /// The messages of [Draft.returned] that the window has: what they brought is
    /// the draft's from now on, and [text] and [items] take its place. Alone, that
    /// is all it says. One that isn't named stays as it is, whatever is stored.
    List<String>? returned,

    /// As in [DraftRef]. Such a box keeps [text] with its [mentions], and [answers].
    String? channelId,
    String? threadId,

    /// The message that [text] answers in a channel. As with [mentions], null beside
    /// a text clears what was stored, and without one it is not looked at.
    DraftAnswerDto? answers,
  }) = _DraftSave;

  factory DraftSave.fromJson(Map<String, dynamic> json) =>
      _$DraftSaveFromJson(json);
}

/// A composer's draft, as the account's database keeps it (the core's
/// `ComposerDraftStore`). Reply to `drafts.get` and `drafts.save`.
@freezed
abstract class Draft with _$Draft {
  const factory Draft({
    @Default('') String text,

    /// What was picked in [text], where its name stands; null: nothing. The host's
    /// own composer keeps its own.
    List<ComposerMentionDto>? mentions,

    /// False where nothing is kept: a temporary or read-only chat, or no
    /// account database. The composer then holds the text only while open.
    @Default(true) bool stored,

    /// What it holds beside its words. Null from a host that keeps that
    /// itself, and in the reply to `drafts.save`.
    List<DraftItemDto>? items,

    /// The model that somebody picked for a new chat, in the reply to
    /// `drafts.get`. Null where nobody did, or nothing is unsent: the usual one
    /// then.
    DraftModelDto? model,

    /// Stands for the account's stored drafts, in the reply to `drafts.get`: the same
    /// word for as long as they are there, and another once they were deleted. Null
    /// where it can't be told, and from a host whose own composer keeps the drafts.
    /// It means nothing else.
    String? keptIn,

    /// The messages that were not sent and are in this answer again, by their ids.
    /// They are kept beside the draft until a save names them
    /// ([DraftSave.returned]): this answer can be lost, or come too late.
    List<String>? returned,

    /// The message that [text] answers in a channel, as it was then. It can be gone
    /// by now: the words go out as an ordinary message then.
    DraftAnswerDto? answers,
  }) = _Draft;

  factory Draft.fromJson(Map<String, dynamic> json) => _$DraftFromJson(json);
}

/// A channel's message that unsent words answer.
@freezed
abstract class DraftAnswerDto with _$DraftAnswerDto {
  const factory DraftAnswerDto({
    required String id,

    /// Who wrote it, and its text.
    @Default('') String name,
    @Default('') String text,
  }) = _DraftAnswerDto;

  factory DraftAnswerDto.fromJson(Map<String, dynamic> json) =>
      _$DraftAnswerDtoFromJson(json);
}

/// The model that a new chat's unsent words are for. No other takes its place by
/// itself.
@freezed
abstract class DraftModelDto with _$DraftModelDto {
  const factory DraftModelDto({
    /// Empty where words for more than one met: somebody has to pick.
    required String id,
    @Default('') String name,

    /// `offered`; `looking` while that is asked, or could not be found out
    /// (`models.changed` once there is another answer: ask again); or
    /// `gone`, also from its own service while another has one of that id. A
    /// coding agent is always `gone` here: only a window's list
    /// (`ModelList.agents`) has those.
    @Default('gone') String state,
  }) = _DraftModelDto;

  factory DraftModelDto.fromJson(Map<String, dynamic> json) =>
      _$DraftModelDtoFromJson(json);
}

/// One thing an unsent message holds beside its words: the [file] or the
/// [context]. One with neither is of a kind this version doesn't know.
@freezed
abstract class DraftItemDto with _$DraftItemDto {
  const factory DraftItemDto({
    DraftFileDto? file,

    /// A knowledge base is one of kind `knowledge` without a `fileId`.
    ContextAttachmentDto? context,
  }) = _DraftItemDto;

  factory DraftItemDto.fromJson(Map<String, dynamic> json) =>
      _$DraftItemDtoFromJson(json);
}

/// A file of an unsent message (the core's `StoredComposerFile`).
@freezed
abstract class DraftFileDto with _$DraftFileDto {
  const factory DraftFileDto({
    required String name,
    @Default(0) int size,

    /// The name of the host's own copy ([KeptDraftFile]).
    String? kept,

    /// The server's id, once it is there.
    String? fileId,

    /// Where it goes: `openWebUi`, `hermes`, `device` or `libreChat`
    /// (`AttachmentRouteDto.destination`). Null while that is not known.
    String? destination,

    /// The account whose server that is.
    String? account,

    /// Sent again only when the person asks for that, and why.
    @Default(false) bool failed,
    String? error,
  }) = _DraftFileDto;

  factory DraftFileDto.fromJson(Map<String, dynamic> json) =>
      _$DraftFileDtoFromJson(json);
}

/// Reply to `POST /draft-files`: the host keeps a copy of the file, which a
/// draft names from now on ([DraftFileDto.kept]).
@freezed
abstract class KeptDraftFile with _$KeptDraftFile {
  const factory KeptDraftFile({required String name}) = _KeptDraftFile;

  factory KeptDraftFile.fromJson(Map<String, dynamic> json) =>
      _$KeptDraftFileFromJson(json);
}

/// One message queued behind a running answer.
@freezed
abstract class QueuedDraftDto with _$QueuedDraftDto {
  const factory QueuedDraftDto({
    required String id,

    /// The text, with the names picked in it in Open WebUI's wire format. As
    /// it goes out, it is written for the model it goes to.
    required String text,

    /// [text] as the queue draws it, where that is not [text]
    /// ([ChatMessageDto.shownText]), and as its editor shows it.
    String? shownText,
    @Default(<ChatFileDto>[]) List<ChatFileDto> files,
    @Default(<ContextAttachmentDto>[]) List<ContextAttachmentDto> context,

    /// Being stopped for, or being sent: it cannot be edited or removed.
    @Default(false) bool frozen,

    /// Every file the draft holds, in order, [files]' and any gone since:
    /// each one's key (`queue.removeFile`) and upload state.
    @Default(<QueuedAttachmentDto>[]) List<QueuedAttachmentDto> attachments,

    /// Whether its files let it go (the core's `ChatDraftReadiness`): one
    /// still uploading holds the whole queue; one failed or gone holds it
    /// until removed. Send Now waits for `ready`.
    @Default(QueueDraftReadiness.ready) QueueDraftReadiness readiness,
  }) = _QueuedDraftDto;

  factory QueuedDraftDto.fromJson(Map<String, dynamic> json) =>
      _$QueuedDraftDtoFromJson(json);
}

/// Whether a queued draft's files let it go (the core's
/// `ChatDraftReadiness`).
enum QueueDraftReadiness { ready, uploading, failed }

/// Where one of a queued draft's files is.
enum QueuedAttachmentStatus {
  /// Uploaded: it goes with the draft.
  ready,
  uploading,

  /// Its upload failed, or the file is no longer held.
  failed,
}

/// One file a queued draft holds.
@freezed
abstract class QueuedAttachmentDto with _$QueuedAttachmentDto {
  const factory QueuedAttachmentDto({
    /// The queue's own id for it: `queue.removeFile` names it.
    required String key,

    /// Null once the file is no longer held.
    String? name,
    @Default(false) bool image,
    @Default(QueuedAttachmentStatus.ready) QueuedAttachmentStatus status,
  }) = _QueuedAttachmentDto;

  factory QueuedAttachmentDto.fromJson(Map<String, dynamic> json) =>
      _$QueuedAttachmentDtoFromJson(json);
}

/// What a Hermes Desktop Gateway takes from the message box while it works
/// (the core's `ComposerBusyHermes`).
enum QueueHermes {
  /// Not a Hermes Desktop chat, or no turn runs there.
  none,

  /// A turn the gateway reports running: Steer and Send Next
  /// (`turns.steer`).
  steer,

  /// A turn streaming that the gateway has not reported running: words go
  /// next (`turns.steer` with `steer: false`), and nothing else.
  nextOnly,
}

/// Where a queue is in handing its drafts over (the core's
/// `ChatDraftQueuePhase`).
enum QueuePhase { idle, stopping, admitting }

/// A chat's queue: the core's `ChatDraftQueue`. Reply to every `queue.*`
/// method and the payload of `queue.changed`.
///
/// Every draft waiting when the answer finishes goes out as one message
/// (the texts joined by a blank line, the files in order), as Open WebUI's
/// own queue does.
@freezed
abstract class QueueState with _$QueueState {
  const factory QueueState({
    required String chatId,
    @Default(<QueuedDraftDto>[]) List<QueuedDraftDto> drafts,
    @Default(QueuePhase.idle) QueuePhase phase,

    /// The last batch was refused before it was sent; nothing goes out
    /// again until `queue.retry` (or an edit).
    @Default(false) bool admissionFailed,

    /// Why the last batch was refused, in the send's own words (what a
    /// refused message's answer would say); null when it says nothing more.
    String? refusal,

    /// The same reason for a UI to say in its own language, as the `args` of
    /// a refused `turns.send` name it: `reason` `fileRefused` with `refusal`
    /// (which file reason) and the `name` and `limit` its sentence takes, or
    /// why the chat's backend took no turn (`backend` and `reason`, `reason`
    /// alone, or `model` alone for a model that is gone), or what to ask first
    /// (`earlierMessagesNotSent`, [SendTurn.earlierMessages]).
    /// Null where there is none; [refusal] is for one a UI does not know.
    Map<String, String>? refusalArgs,

    /// The answer the queue waited for failed: the queued messages hold
    /// until `queue.retry` (the user's Send), or until a later answer ends
    /// well, instead of following it into the same failure. A stopped or
    /// finished answer sends them at once.
    @Default(false) bool held,

    /// Each message's Send Now (`queue.sendNow`: stop the running answer,
    /// then send that message) is offered: while an answer runs in the chat,
    /// or while a Stop the queue asked for is refused and owed (the core's
    /// `chatDraftSendNowOffered`). Not while [held], nor after a refused
    /// batch with nothing to stop: `queue.retry` is the way then.
    @Default(false) bool sendNowOffered,

    /// A message typed now would be queued rather than sent: an answer is
    /// running in a chat that takes queued turns. That is every chat but a
    /// Hermes session's own on a Desktop Gateway ([hermes]).
    @Default(false) bool offer,

    /// A reply is being written in the chat: one streaming, or a Hermes
    /// Desktop turn the gateway runs (a recovered one too). With [stop],
    /// [offer] and [hermes], what the message box offers is the core's
    /// `composerBusyActions` (`busy_composer.json`).
    @Default(false) bool answering,

    /// That reply is this account's to stop (`turns.stop`), and is being
    /// written: not another person's in a shared chat, nor an answer that
    /// waits in the outbox.
    @Default(false) bool stop,

    /// What a Hermes Desktop Gateway takes while it works.
    @Default(QueueHermes.none) QueueHermes hermes,

    /// What is queued here is in the chat's message box again if Conduit ends
    /// before it was sent. False in a chat that keeps no drafts, such as a
    /// temporary one: it is lost then.
    @Default(false) bool kept,

    /// Only on `queue.add`'s reply: the first message queued in the queue
    /// controller's life (the app's on a phone, each chat's on a daemon).
    /// Only where they are not [kept], which is said once.
    @Default(false) bool firstInSession,
  }) = _QueueState;

  factory QueueState.fromJson(Map<String, dynamic> json) =>
      _$QueueStateFromJson(json);
}

/// Params for `queue.add`: what the composer holds, queued behind the
/// running answer.
@freezed
abstract class QueueAdd with _$QueueAdd {
  const factory QueueAdd({
    required String chatId,
    required String text,
    @Default(<ComposerMentionDto>[]) List<ComposerMentionDto> mentions,

    /// Ids of files already uploaded through `/upload`, or picked from the
    /// server's files.
    @Default(<String>[]) List<String> fileIds,
    @Default(<ContextAttachmentDto>[]) List<ContextAttachmentDto> context,

    /// The windows' message box queues what it holds: the draft stored for it
    /// (`drafts.get`), words and files, is empty once the message is stored,
    /// as with `turns.send`'s `fromDraft`. Nothing where it isn't stored
    /// ([QueueState.kept]).
    @Default(false) bool fromDraft,

    /// Queue in the app's open chat (`chats.open`), as `turns.send`'s
    /// `openChat`: [chatId] is that chat's. Refused (`rpc.unsupported`) by a
    /// host with no such chat; refused (`conflict`) once another is open.
    @Default(false) bool openChat,

    /// With [openChat]: the app composer's tray as the page showed it, the
    /// key of every file (uploading ones too: the queue waits for them) and
    /// every context attachment (the core's `composerTrayFileKey` and
    /// `composerTrayContextKey`). The draft takes the whole tray, which
    /// empties. Refused (`conflict`, `trayChanged`), writing nothing, when
    /// the tray holds anything else, or lacks a named item. Not with
    /// [fileIds] or [context], nor without [openChat] (`invalidParams`).
    /// Null with [openChat]: refused (`composerHolds`) while the tray holds
    /// anything.
    List<String>? shownTray,
  }) = _QueueAdd;

  factory QueueAdd.fromJson(Map<String, dynamic> json) =>
      _$QueueAddFromJson(json);
}

/// Params naming one queued draft: `queue.remove`, `queue.sendNow` and
/// `queue.restore`.
@freezed
abstract class QueueDraftRef with _$QueueDraftRef {
  const factory QueueDraftRef({
    required String chatId,
    required String draftId,
  }) = _QueueDraftRef;

  factory QueueDraftRef.fromJson(Map<String, dynamic> json) =>
      _$QueueDraftRefFromJson(json);
}

/// Params for `queue.retry`: chat [id]'s queue.
@freezed
abstract class QueueRetry with _$QueueRetry {
  const factory QueueRetry({
    required String id,

    /// As [SendTurn.earlierMessages]: messages that wait in a temporary chat a
    /// Direct or Apple model was asked in last, for a model of the account's.
    /// Refused without it, they stay as they are.
    String? earlierMessages,

    /// The one draft of a `queue.sendNow` that ended in `admissionFailed`, to go
    /// on with just that one: the others wait for its answer. Nothing goes when
    /// it is not queued any more. Null sends everything that waits.
    String? draftId,
  }) = _QueueRetry;

  factory QueueRetry.fromJson(Map<String, dynamic> json) =>
      _$QueueRetryFromJson(json);
}

/// Params for `queue.removeFile`: one file of a queued draft, by its
/// [QueuedAttachmentDto.key]. A draft of files alone goes with its last.
@freezed
abstract class QueueFileRef with _$QueueFileRef {
  const factory QueueFileRef({
    required String chatId,
    required String draftId,
    required String key,
  }) = _QueueFileRef;

  factory QueueFileRef.fromJson(Map<String, dynamic> json) =>
      _$QueueFileRefFromJson(json);
}

/// Params for `queue.edit`: [text] is what became of [QueuedDraftDto.shownText].
/// Each picked name it left alone stays one.
@freezed
abstract class QueueEdit with _$QueueEdit {
  const factory QueueEdit({
    required String chatId,
    required String draftId,
    required String text,
  }) = _QueueEdit;

  factory QueueEdit.fromJson(Map<String, dynamic> json) =>
      _$QueueEditFromJson(json);
}

/// Reply to `queue.sendNow`.
@freezed
abstract class QueueSendNowResult with _$QueueSendNowResult {
  const factory QueueSendNowResult({
    /// The core's `ChatDraftSendNowOutcome`: `admitted`, `unavailable`,
    /// `blockedByUpload`, `stopFailed`, `changed` or `admissionFailed`.
    required String outcome,
    required QueueState queue,
  }) = _QueueSendNowResult;

  factory QueueSendNowResult.fromJson(Map<String, dynamic> json) =>
      _$QueueSendNowResultFromJson(json);
}
