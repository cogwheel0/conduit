/// HTTP paths served next to the RPC socket, for payloads that do not belong
/// in JSON-RPC frames.
abstract final class ConduitHttpRoutes {
  /// `POST` multipart; streamed straight to the attachment queue so a 2 GB
  /// file never lands in a JSON string.
  ///
  /// `x-conduit-account` (percent-encoded, optional): the account whose server
  /// the file is for. Refused (`auth.sessionExpired`), unread, when another one
  /// is in use: the window hears of a switch after the daemon made it.
  static const String upload = '/upload';

  /// `GET /files/{serverId}/{fileId}` — proxied with the server's auth, TLS
  /// policy, and cookie jar applied, so `<img src>` works without the
  /// renderer ever holding a credential.
  static String file(String serverId, String fileId) =>
      '/files/$serverId/$fileId';

  /// `GET /files/{serverId}/models/{modelId}` -- a model's profile image
  /// ([WorkspaceImageSource.server]), asked of the server with the
  /// account's credential: the image the model keeps, or a picture at an
  /// address on the server itself. 404 when it has none (the window draws
  /// the model's initial); never an address on another site.
  static String modelImage(String serverId, String modelId) =>
      '/files/$serverId/models/${Uri.encodeComponent(modelId)}';

  /// `GET /tts/{jobId}` — audio for an `<audio>` element.
  static String tts(String jobId) => '/tts/$jobId';

  /// `POST` a recording as the body, its type as `content-type`: its
  /// transcription as a `VoiceTranscript`, by the active server or, with
  /// the local engine, on this device (whisper on a computer, the system's
  /// recognizer on a phone) -- which takes 16 kHz mono WAV only. The saved
  /// language applies.
  ///
  /// Query: `engine` (`server` or `local`; the saved one when absent), and
  /// whose recording it is, which says the server that may hear it: `model`
  /// (a model id: an Open WebUI server, the Voice Provider, a Hermes gateway
  /// or a LibreChat server), or `chatId` (the stored chat's own model), or
  /// `note=true` (the account's Open WebUI server). None hears one that names
  /// nothing. `x-conduit-account` as for [upload].
  static const String transcribe = '/transcribe';

  /// `GET /recordings/{id}?chatId=&folderId=` -- a saved recording
  /// (`recordings.*`) as 16 kHz mono WAV, for Export and for transcribing
  /// it on this computer. `&openChat=1`: of the app's open chat's draft, as
  /// `RecordingRef.openChat`.
  ///
  /// `GET /recordings/{id}?noteId=` -- one of a note's recordings still
  /// waiting to go to the server (`notes.recordings`), as it was recorded
  /// (its type as `content-type`), for playing it.
  static String recording(String id) => '/recordings/$id';

  /// `WS /terminal/{handle}` — raw byte tunnel to the Open WebUI terminal
  /// socket with auth added.
  static String terminal(String handle) => '/terminal/$handle';

  /// `POST` with the headers `x-conduit-terminal` (a handle) and
  /// `x-conduit-directory`: an upload into a terminal's files rather than
  /// to Open WebUI. Same body as [upload].
  static const String terminalUpload = '/terminal-upload';

  /// `POST`, the file's bytes as the raw body: a file or image for a
  /// message to the Hermes gateway in use, kept on this computer until that
  /// message is sent (`turns.send` names it by the id this answers, as an
  /// `UploadedFile`). Never sent to Open WebUI: a turn to any other model
  /// that names it is refused. Refused (400) while the connection takes no
  /// files (`ComposerOptions.hermesFiles`), and past the Hermes limits. A file
  /// that is too large, empty or no PDF is refused with `reason:
  /// fileRefused`, as `turns.send` refuses one: `refusal` (the core's
  /// `FileRefusalReason`), `name` and `limit` (MB).
  ///
  /// Headers: `authorization` (the bearer token); `x-conduit-filename`,
  /// the file's name, percent-encoded (required); `content-type`, the
  /// file's type (optional: an image is also known by its name);
  /// `content-length` (optional: one that declares a body past the
  /// per-file limit is refused before the body is read; without it the body
  /// is read until it passes that limit, then refused);
  /// `x-conduit-hold-key`, the composer's file, and
  /// `x-conduit-hold-sequence`, this try of it (optional: one copy is held
  /// per key, the newest try's, and a newer try lets the older copy go
  /// before it is counted).
  static const String hermesFiles = '/hermes-files';

  /// `POST`, the file's bytes as the raw body: a file or image for the next
  /// message to a Direct (or Apple) model, kept on this computer until that
  /// message is sent, then carried by the model's own request: a document's
  /// text, a PDF for a model that reads PDFs, an image inline. Never sent to
  /// Open WebUI: the core decides where a chat's files go
  /// (`ComposerOptions.attachmentRoute`), and this takes a file only when that
  /// is `device`. `turns.send` names it by the id this answers, as an
  /// `UploadedFile`; `files.releaseHeld` lets it go unsent.
  ///
  /// Headers: `authorization`; `x-conduit-filename` (percent-encoded,
  /// required); `content-type` (optional); `content-length` (optional);
  /// `x-conduit-model`, the model the message goes to (percent-encoded,
  /// required); `x-conduit-chat`, the open chat (absent for a new one);
  /// `x-conduit-tray`, the message's other files as `name:size:kind`
  /// entries (`kind` `image` or `file`), percent-encoded and comma-separated,
  /// so the per-message limits are checked as the phone checks them;
  /// `x-conduit-hold-key` and `x-conduit-hold-sequence` (one copy is held per
  /// key, the newest try's). Refused (400, with `args.reason` the core's
  /// `DirectAttachmentRefusal` and `args.limit`) past those limits, and (409,
  /// `reason: notDevice`) when the chat's files do not go to this device. The
  /// phone's own host refuses it (501): its tray holds its files.
  static const String directFiles = '/direct-files';

  /// `POST`, the file's bytes as the raw body: the host keeps a copy of a file
  /// attached to an unsent message, so that it is there again after a restart.
  /// Answers a `KeptDraftFile`, whose name `drafts.save` then gives the draft.
  /// The host deletes the copy once no draft names it; `files.releaseHeld`
  /// lets one go that none ever did. Refused (409) for a chat that keeps no
  /// draft, a temporary one. Headers: `authorization`; `x-conduit-filename`
  /// (percent-encoded, required); `x-conduit-chat`, the open chat, or
  /// `x-conduit-folder`, a new chat's (percent-encoded, optional).
  ///
  /// `GET /draft-files/{name}`, with the same chat or folder: the bytes again,
  /// for a name that this chat's draft holds (404 otherwise).
  ///
  /// The phone's own host refuses both (501): its tray keeps its files.
  static const String draftFiles = '/draft-files';

  /// `GET /chat-pictures/{name}`: a picture that a chat holds itself
  /// (`ChatFileDto.inChat`), for the account in charge. Header
  /// `x-conduit-chat`, the chat as the window names it (percent-encoded,
  /// required). 404 when that chat has no such picture, or what it has is none
  /// of the kind it says. A host that names no pictures so has none.
  static const String chatPictures = '/chat-pictures';

  /// `POST`, the file's bytes as the raw body: a file for a message to a
  /// LibreChat model, sent at once to the LibreChat server of the account in
  /// use, which keeps it for the turn that names its `id`. Taken only for a
  /// model whose files go to LibreChat (`reason: notLibreChat`, 409,
  /// otherwise). Headers as [upload]'s, with `x-conduit-model` (required,
  /// percent-encoded). Refused (400, `args.limit`) past the server's own
  /// limit before the body is read, and (`auth.sessionExpired`) when another
  /// LibreChat account came into use meanwhile; a failure carries the
  /// `/upload` retry args. The phone's own host refuses it (501): its tray
  /// sends its files.
  static const String libreChatFiles = '/librechat-files';

  /// `GET /media/image?url=` and `GET /media/pdf?url=` -- a picture or a
  /// PDF an answer links to on another site, fetched for the window: no
  /// cookies or credentials, no `Referer`, never retried, and refused past
  /// a size or a time limit, or when the bytes are not what was asked for.
  static const String media = '/media';

  /// The JSON-RPC WebSocket itself.
  static const String rpc = '/rpc';
}
