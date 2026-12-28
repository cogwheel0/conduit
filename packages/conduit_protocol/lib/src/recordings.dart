import 'package:freezed_annotation/freezed_annotation.dart';

part 'recordings.freezed.dart';
part 'recordings.g.dart';

/// Names the draft whose recordings these are: a stored chat's, or a new
/// chat's (in a folder, or none), as `drafts.*` does. Params for
/// `recordings.list` and `recordings.begin`.
///
/// A recording is the audio of a dictation, kept in the account's database
/// with the unsent draft (never in chat history or a sync payload) until
/// the draft is sent or the recording discarded. A temporary or read-only
/// chat keeps none.
@freezed
abstract class RecordingTarget with _$RecordingTarget {
  const factory RecordingTarget({
    /// Null for a chat not started yet.
    String? chatId,

    /// A new chat's folder; ignored with a [chatId].
    String? folderId,

    /// The draft of the chat the app's own interface has open, resolved as
    /// the app's composer resolves it (its folder, and its temporary and
    /// read-only rules), on a host that follows the app's chat (the
    /// phone's); `rpc.unsupported` elsewhere. [chatId] then names the chat
    /// the caller sees open (null: a new chat), refused `resource.conflict`
    /// (`reason: closed`) when the app has another; [folderId] is
    /// `rpc.invalidParams`, since the app knows its new chat's folder.
    @Default(false) bool openChat,
  }) = _RecordingTarget;

  factory RecordingTarget.fromJson(Map<String, dynamic> json) =>
      _$RecordingTargetFromJson(json);
}

/// What went wrong with a saved recording: its capture was cut short
/// (`capture`, so the audio may be incomplete), or it was not turned into
/// text (`transcription`). Kept in memory beside the recording until it is
/// transcribed, discarded or sent; a relaunch forgets it.
@JsonEnum(fieldRename: FieldRename.none)
enum RecordingFailure { capture, transcription }

/// One saved recording: 16 kHz mono 16-bit PCM.
@freezed
abstract class RecordingDto with _$RecordingDto {
  const factory RecordingDto({
    required String id,

    /// When it started, in milliseconds since the epoch.
    @Default(0) int createdAt,
    @Default(0) int byteCount,

    /// How long it is, from [byteCount].
    @Default(0) int durationMs,

    /// Its newest failure, from a dictation or a `recordings.transcribe`;
    /// null when nothing went wrong or it has been transcribed since.
    RecordingFailure? failure,

    /// When [failure] was noted, as a count that only grows: of a draft's
    /// recordings, the one with the largest is the failure to show.
    int? failureNoted,

    /// [failure] is for the server's address: it takes files at its https one
    /// only.
    @Default(false) bool failureNeedsHttps,
  }) = _RecordingDto;

  factory RecordingDto.fromJson(Map<String, dynamic> json) =>
      _$RecordingDtoFromJson(json);
}

/// Reply to `recordings.list`, `recordings.discard` and
/// `recordings.clearFailure`: the draft's recordings, oldest first.
@freezed
abstract class RecordingList with _$RecordingList {
  const factory RecordingList({
    /// False when the draft keeps none (a temporary or read-only chat).
    @Default(true) bool stored,
    @Default(<RecordingDto>[]) List<RecordingDto> recordings,
  }) = _RecordingList;

  factory RecordingList.fromJson(Map<String, dynamic> json) =>
      _$RecordingListFromJson(json);
}

/// Reply to `recordings.begin`: the new recording, or none when the draft
/// keeps no recordings (the window then holds the audio itself).
@freezed
abstract class RecordingStarted with _$RecordingStarted {
  const factory RecordingStarted({String? id, @Default(true) bool stored}) =
      _RecordingStarted;

  factory RecordingStarted.fromJson(Map<String, dynamic> json) =>
      _$RecordingStartedFromJson(json);
}

/// Params for `recordings.append`: the next audio of an open recording.
@freezed
abstract class RecordingChunk with _$RecordingChunk {
  const factory RecordingChunk({
    required String id,

    /// 16 kHz mono 16-bit little-endian PCM, base64.
    required String pcm,
  }) = _RecordingChunk;

  factory RecordingChunk.fromJson(Map<String, dynamic> json) =>
      _$RecordingChunkFromJson(json);
}

/// Reply to `recordings.append` and `recordings.close`: how much of the
/// recording is safely stored.
@freezed
abstract class RecordingSaved with _$RecordingSaved {
  const factory RecordingSaved({
    required String id,
    @Default(0) int savedBytes,

    /// Closed with nothing in it, so not kept.
    @Default(false) bool discarded,
  }) = _RecordingSaved;

  factory RecordingSaved.fromJson(Map<String, dynamic> json) =>
      _$RecordingSavedFromJson(json);
}

/// Params for `recordings.close` and `recordings.discard`, and for
/// `GET /recordings/{id}` (as its query, `openChat=1`): a recording of a
/// draft.
@freezed
abstract class RecordingRef with _$RecordingRef {
  const factory RecordingRef({
    required String id,
    String? chatId,
    String? folderId,

    /// As [RecordingTarget.openChat].
    @Default(false) bool openChat,
  }) = _RecordingRef;

  factory RecordingRef.fromJson(Map<String, dynamic> json) =>
      _$RecordingRefFromJson(json);
}

/// Params for `recordings.clearFailure`: a recording was transcribed outside
/// the services, by the Mac's own recognizer.
@freezed
abstract class RecordingFailureRef with _$RecordingFailureRef {
  const factory RecordingFailureRef({
    required String id,
    String? chatId,
    String? folderId,

    /// The [RecordingDto.failureNoted] that is over: one noted since stays.
    required int noted,

    /// As [RecordingTarget.openChat].
    @Default(false) bool openChat,
  }) = _RecordingFailureRef;

  factory RecordingFailureRef.fromJson(Map<String, dynamic> json) =>
      _$RecordingFailureRefFromJson(json);
}

/// Params for `recordings.transcribe`: a saved recording, as text.
@freezed
abstract class RecordingTranscribe with _$RecordingTranscribe {
  const factory RecordingTranscribe({
    required String id,
    String? chatId,
    String? folderId,

    /// `server` (the model's backend) or `local` (on this device: whisper
    /// on a computer, the system's recognizer on a phone). `local` never
    /// sends the audio anywhere.
    @Default('server') String engine,

    /// The chat's model, whose backend transcribes on the server.
    String? modelId,

    /// As [RecordingTarget.openChat].
    @Default(false) bool openChat,
  }) = _RecordingTranscribe;

  factory RecordingTranscribe.fromJson(Map<String, dynamic> json) =>
      _$RecordingTranscribeFromJson(json);
}
