import 'package:freezed_annotation/freezed_annotation.dart';

part 'dictation.freezed.dart';
part 'dictation.g.dart';

/// Params for `dictation.status`: what dictation is for. The model names
/// the backend that transcribes on the server: an Open WebUI server for its
/// models, the Voice Provider for Direct and Apple models, a Hermes
/// gateway for Hermes, a LibreChat server for its own.
@freezed
abstract class DictationTarget with _$DictationTarget {
  const factory DictationTarget({
    /// The chat's model, or null for the one stored chat [chatId] was saved
    /// with. Named neither, and no [note], no server is offered.
    String? modelId,

    /// The stored chat, for a window that shows no model in it.
    String? chatId,

    /// Dictation into a note, which only its account's Open WebUI server may
    /// write down, whatever else is named.
    @Default(false) bool note,
  }) = _DictationTarget;

  factory DictationTarget.fromJson(Map<String, dynamic> json) =>
      _$DictationTargetFromJson(json);
}

/// Why transcribing on the device cannot run here now
/// (`DictationStatus.localUnavailable`), so a UI can show the choice
/// dimmed and say why:
/// * `notInThisBuild`: this build has no on-device engine (a computer
///   without whisper's library, Android without ML Kit's speech).
/// * `needsNewerSystem`: the system is too old (iOS before 26, Android
///   before 12).
/// * `languageNotSupported`: the system's recognizer cannot transcribe the
///   chosen language on this device.
/// * `permissionDenied`: speech recognition is refused for the app in the
///   system's settings.
/// * `needsModel`: whisper has no model downloaded yet.
@JsonEnum(fieldRename: FieldRename.none)
enum LocalTranscriptionUnavailable {
  notInThisBuild,
  needsNewerSystem,
  languageNotSupported,
  permissionDenied,
  needsModel,
}

/// Reply to `dictation.status`: which engine dictation uses now, and what
/// each one can do. The window records; the daemon only transcribes.
@freezed
abstract class DictationStatus with _$DictationStatus {
  const factory DictationStatus({
    /// `device` (this computer's own speech recognition), `server`, or
    /// `local` (whisper on this computer): Settings › Audio's choice.
    @Default('device') String engine,

    /// Whether the target's backend transcribes speech.
    @Default(false) bool serverAvailable,

    /// Which backend that is: `openWebUi`, `hermes`, `direct` or
    /// `libreChat`; null when there is none. A Direct or Apple chat's is
    /// `direct` also while no Voice Provider is set up to transcribe.
    String? serverSource,

    /// Whether this build transcribes on the device at all: whisper's
    /// library on a computer, the system's recognizer on a phone.
    @Default(false) bool localAvailable,

    /// Whether `local` can transcribe now (whisper: the chosen model
    /// downloaded; a phone: the system, the language and the permission).
    @Default(false) bool localReady,

    /// Why `local` cannot transcribe now; null when [localReady].
    LocalTranscriptionUnavailable? localUnavailable,

    /// The whisper model chosen, by id (`base.en`).
    String? localModel,

    /// The transcription language (`de`, `pt-BR`), or null for automatic. With
    /// `local` and an English-only model it is `en`, whatever is chosen.
    String? language,

    /// How long a pause ends dictation, in milliseconds.
    @Default(2000) int silenceMs,
  }) = _DictationStatus;

  factory DictationStatus.fromJson(Map<String, dynamic> json) =>
      _$DictationStatusFromJson(json);
}
