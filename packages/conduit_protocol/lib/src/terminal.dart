import 'package:freezed_annotation/freezed_annotation.dart';

part 'terminal.freezed.dart';
part 'terminal.g.dart';

/// A terminal server the account can use: one of Open WebUI's own
/// (`system`), or one the user added to their settings (`direct`).
@freezed
abstract class TerminalServerDto with _$TerminalServerDto {
  const factory TerminalServerDto({
    /// What selects it: a system server's id, a direct server's URL.
    required String id,
    @Default('') String name,

    /// `system` or `direct`.
    @Default('system') String kind,

    /// Only usable from a chat that has been saved, not a new one.
    @Default(false) bool requiresSavedChat,

    /// One of the user's own devices, which the server reaches through
    /// Tether: listed under Your Devices.
    @Default(false) bool device,

    /// For the terminal page alone: one of the account's own, which its server
    /// takes for no chat any more (Open WebUI 0.13.4).
    @Default(false) bool pageOnly,
  }) = _TerminalServerDto;

  factory TerminalServerDto.fromJson(Map<String, dynamic> json) =>
      _$TerminalServerDtoFromJson(json);
}

/// Params for `terminal.servers`: the servers usable in [scopeId], a chat
/// id. Empty lists every one the account's chats may use, a server that
/// needs a saved chat marked `requiresSavedChat`: the terminal page, which
/// opens outside any chat, cannot use that one.
@freezed
abstract class TerminalScope with _$TerminalScope {
  const factory TerminalScope({@Default('') String scopeId}) = _TerminalScope;

  factory TerminalScope.fromJson(Map<String, dynamic> json) =>
      _$TerminalScopeFromJson(json);
}

/// Reply to `terminal.servers` and `terminal.select`.
@freezed
abstract class TerminalServers with _$TerminalServers {
  const factory TerminalServers({
    @Default(<TerminalServerDto>[]) List<TerminalServerDto> servers,

    /// The one chats send as `terminal_id`, and the page opens.
    String? selectedId,
  }) = _TerminalServers;

  factory TerminalServers.fromJson(Map<String, dynamic> json) =>
      _$TerminalServersFromJson(json);
}

/// Params for `terminal.select`: null selects none.
@freezed
abstract class TerminalSelect with _$TerminalSelect {
  const factory TerminalSelect({
    String? serverId,

    /// The chat it is selected from, empty for none: a server that needs a
    /// saved chat is selected from a saved one only. Where each chat has its own
    /// (`ComposerOptions.chatTerminal`), a saved one's is that chat's alone.
    @Default('') String scopeId,
  }) = _TerminalSelect;

  factory TerminalSelect.fromJson(Map<String, dynamic> json) =>
      _$TerminalSelectFromJson(json);
}

/// Params for `terminal.attach`.
@freezed
abstract class TerminalAttach with _$TerminalAttach {
  const factory TerminalAttach({
    required String serverId,
    @Default('') String scopeId,

    /// The model a terminal made per model is opened for, as when a reply of
    /// another model than the chat's shows a file. Null for the scope's own.
    String? modelId,

    /// The account it is asked for: refused with `auth.sessionExpired` once
    /// another is in use. Null for whichever is.
    String? accountId,
  }) = _TerminalAttach;

  factory TerminalAttach.fromJson(Map<String, dynamic> json) =>
      _$TerminalAttachFromJson(json);
}

/// What a terminal's listening port opens in.
enum TerminalPortsOpen {
  /// A preview of the page (`terminal.previewPort`).
  preview,

  /// The Computer viewer, on a tab of the machine's own browser at the port
  /// (`computer.open` with the handle and the port).
  computer,

  /// Nothing: the port is listed only. The server shows a machine's ports
  /// only in its own browser, which this machine does not have.
  listed,
}

/// Reply to `terminal.attach`: a handle for the server in that scope.
/// The shell is `WS /terminal/{handle}`: the page's newest live one, or a new
/// one. `?last=` names the one the page had, which goes before the newest;
/// `?shell=` one of `terminal.shells`, which it is or the socket closes. Files,
/// ports and uploads name the handle too. The daemon holds the
/// credential; the handle is all the window has.
@freezed
abstract class TerminalAttached with _$TerminalAttached {
  const factory TerminalAttached({
    required String handle,

    /// Where the shell starts, and the files panel opens.
    @Default('/') String cwd,

    /// Whether the server says it has a terminal at all.
    @Default(true) bool supported,

    /// Whether `terminal.shells` can tell which shells of the page run: not
    /// for a server that may list everyone's. Of a direct terminal, whose key
    /// several people may use, those that Conduit began on this device.
    @Default(false) bool listsShells,

    /// What the terminal's listening ports open in.
    @Default(TerminalPortsOpen.preview) TerminalPortsOpen portsOpenIn,
  }) = _TerminalAttached;

  factory TerminalAttached.fromJson(Map<String, dynamic> json) =>
      _$TerminalAttachedFromJson(json);
}

/// Params naming a path through a handle.
@freezed
abstract class TerminalPath with _$TerminalPath {
  const factory TerminalPath({required String handle, required String path}) =
      _TerminalPath;

  factory TerminalPath.fromJson(Map<String, dynamic> json) =>
      _$TerminalPathFromJson(json);
}

@freezed
abstract class TerminalEntry with _$TerminalEntry {
  const factory TerminalEntry({
    required String name,

    /// Absolute; a directory's ends in `/`.
    required String path,
    @Default(false) bool directory,
    int? size,
    int? modifiedAtMs,
  }) = _TerminalEntry;

  factory TerminalEntry.fromJson(Map<String, dynamic> json) =>
      _$TerminalEntryFromJson(json);
}

/// Reply to `terminal.list`: one directory, folders first.
@freezed
abstract class TerminalListing with _$TerminalListing {
  const factory TerminalListing({
    required String path,
    @Default(<TerminalEntry>[]) List<TerminalEntry> entries,
  }) = _TerminalListing;

  factory TerminalListing.fromJson(Map<String, dynamic> json) =>
      _$TerminalListingFromJson(json);
}

/// An HTML file's text as a page. The page may load nothing.
@freezed
abstract class TerminalHtmlFile with _$TerminalHtmlFile {
  const factory TerminalHtmlFile({
    /// Too long to be drawn: its source alone.
    @Default(false) bool tooLong,

    /// It would load something it doesn't hold itself.
    @Default(false) bool missesParts,
  }) = _TerminalHtmlFile;

  factory TerminalHtmlFile.fromJson(Map<String, dynamic> json) =>
      _$TerminalHtmlFileFromJson(json);
}

/// Reply to `terminal.read` and `terminal.download`: [text] when the
/// server read it as text, otherwise the bytes as [base64].
@freezed
abstract class TerminalFileContent with _$TerminalFileContent {
  const factory TerminalFileContent({
    required String name,
    @Default('application/octet-stream') String contentType,

    /// The file that was read, for a download of the same one: what a
    /// relative path names changes with the terminal's folder.
    String? path,
    String? text,
    String? base64,

    /// Set for an HTML file read as [text], which can be drawn as a page.
    TerminalHtmlFile? html,
  }) = _TerminalFileContent;

  factory TerminalFileContent.fromJson(Map<String, dynamic> json) =>
      _$TerminalFileContentFromJson(json);
}

enum TerminalFileOp { mkdir, delete, move }

/// Params for `terminal.fileAction`. [destination] is where a move goes.
@freezed
abstract class TerminalFileAction with _$TerminalFileAction {
  const factory TerminalFileAction({
    required String handle,
    required TerminalFileOp op,
    required String path,
    String? destination,
  }) = _TerminalFileAction;

  factory TerminalFileAction.fromJson(Map<String, dynamic> json) =>
      _$TerminalFileActionFromJson(json);
}

@freezed
abstract class TerminalPort with _$TerminalPort {
  const factory TerminalPort({required int port, int? pid, String? process}) =
      _TerminalPort;

  factory TerminalPort.fromJson(Map<String, dynamic> json) =>
      _$TerminalPortFromJson(json);
}

/// Reply to `terminal.ports`: what is listening on the terminal's machine.
@freezed
abstract class TerminalPorts with _$TerminalPorts {
  const factory TerminalPorts({
    @Default(<TerminalPort>[]) List<TerminalPort> ports,
  }) = _TerminalPorts;

  factory TerminalPorts.fromJson(Map<String, dynamic> json) =>
      _$TerminalPortsFromJson(json);
}

/// The chat a shell was made in, when that isn't the page's.
enum TerminalShellChat {
  /// A saved chat, with its title where the core has it.
  saved,

  /// Gone from the server, which lets nobody join its shells: one can only be
  /// ended.
  deleted,
  temporary,

  /// None: a terminal page beside no chat.
  none,

  /// A channel, a folder, or a chat of another backend.
  other,
}

/// A shell that runs on the terminal's server.
@freezed
abstract class TerminalShellDto with _$TerminalShellDto {
  const factory TerminalShellDto({
    required String id,
    int? startedAtMs,

    /// What runs in it now, such as `vim`, where the server says.
    String? program,

    /// Whether the handle's page shows it.
    @Default(false) bool shown,

    /// The chat it was made in, as the server names it, that chat's title and
    /// what it is. All null for a shell of the handle's own page.
    String? chatId,
    String? chatTitle,
    TerminalShellChat? chatKind,
  }) = _TerminalShellDto;

  factory TerminalShellDto.fromJson(Map<String, dynamic> json) =>
      _$TerminalShellDtoFromJson(json);
}

/// Reply to `terminal.shells`: the live shells of the handle's page, then the
/// account's others ([TerminalShellDto.chatKind]), each newest first. Empty
/// without [TerminalAttached.listsShells].
@freezed
abstract class TerminalShells with _$TerminalShells {
  const factory TerminalShells({
    @Default(<TerminalShellDto>[]) List<TerminalShellDto> shells,

    /// A direct terminal's: only the shells that Conduit began on this device,
    /// which hosts say below the list.
    @Default(false) bool onlyBegunHere,
  }) = _TerminalShells;

  factory TerminalShells.fromJson(Map<String, dynamic> json) =>
      _$TerminalShellsFromJson(json);
}

/// Params for `terminal.endShell`: a shell `terminal.shells` listed.
@freezed
abstract class TerminalShellRef with _$TerminalShellRef {
  const factory TerminalShellRef({
    required String handle,
    required String shellId,
  }) = _TerminalShellRef;

  factory TerminalShellRef.fromJson(Map<String, dynamic> json) =>
      _$TerminalShellRefFromJson(json);
}

/// Params naming a handle.
@freezed
abstract class TerminalHandleRef with _$TerminalHandleRef {
  const factory TerminalHandleRef({required String handle}) =
      _TerminalHandleRef;

  factory TerminalHandleRef.fromJson(Map<String, dynamic> json) =>
      _$TerminalHandleRefFromJson(json);
}

/// Params for `terminal.previewPort`.
@freezed
abstract class TerminalPortRef with _$TerminalPortRef {
  const factory TerminalPortRef({required String handle, required int port}) =
      _TerminalPortRef;

  factory TerminalPortRef.fromJson(Map<String, dynamic> json) =>
      _$TerminalPortRefFromJson(json);
}

/// Reply to `terminal.previewPort`: an address on this computer that
/// shows the port, for a web view or the system browser. It carries a key
/// the first visit swaps for a cookie, and a `to` query (a path on the
/// port, `/` by default) says where that visit lands; the daemon adds the
/// credential, and a sign-in proxy's cookies, on the way through.
@freezed
abstract class TerminalPreview with _$TerminalPreview {
  const factory TerminalPreview({
    required String url,

    /// Scripts a web view showing the preview runs at the start of each
    /// page (the core's `terminalPreviewNavigationScript`).
    @Default(<String>[]) List<String> scripts,

    /// The terminal the page comes from, which [url] doesn't say: what a web
    /// view showing the preview asks `tailscale.webviewProxy` with.
    @Default('') String server,
  }) = _TerminalPreview;

  factory TerminalPreview.fromJson(Map<String, dynamic> json) =>
      _$TerminalPreviewFromJson(json);
}

/// Payload of `terminal.displayFile`: a model's tool asks to show a file
/// from the chat's terminal, scoped to the chat.
@freezed
abstract class TerminalDisplayFile with _$TerminalDisplayFile {
  const factory TerminalDisplayFile({
    required String chatId,
    required String path,

    /// For a PDF, the 1-based page to open at; null for the first.
    int? page,

    /// The model whose answer shows it: a terminal made per model is its own.
    /// Null when it is not known.
    String? modelId,
  }) = _TerminalDisplayFile;

  factory TerminalDisplayFile.fromJson(Map<String, dynamic> json) =>
      _$TerminalDisplayFileFromJson(json);
}


/// Params for `terminal.watch`: keep [path]'s listing and the listening
/// ports live, through the terminal's events socket (Open Terminal's
/// `/events`, relayed by Open WebUI 0.13). Calling it again moves the
/// watch to another directory.
@freezed
abstract class TerminalWatch with _$TerminalWatch {
  const factory TerminalWatch({required String handle, required String path}) =
      _TerminalWatch;

  factory TerminalWatch.fromJson(Map<String, dynamic> json) =>
      _$TerminalWatchFromJson(json);
}

/// Reply to `terminal.watch`.
@freezed
abstract class TerminalWatching with _$TerminalWatching {
  const factory TerminalWatching({
    /// Whether the server reports changes at all. When false the window
    /// refreshes on demand, as before.
    @Default(false) bool live,
  }) = _TerminalWatching;

  factory TerminalWatching.fromJson(Map<String, dynamic> json) =>
      _$TerminalWatchingFromJson(json);
}

/// Payload of `terminal.changed`: what changed on a watched handle's
/// machine. [files] when the watched directory changed (list it again);
/// [ports] when the listening ports changed, with the new list.
@freezed
abstract class TerminalChanged with _$TerminalChanged {
  const factory TerminalChanged({
    required String handle,
    @Default(false) bool files,
    List<TerminalPort>? ports,
  }) = _TerminalChanged;

  factory TerminalChanged.fromJson(Map<String, dynamic> json) =>
      _$TerminalChangedFromJson(json);
}

/// Where a terminal's file is (`ChatFileDto.terminal`), for
/// `terminal.attach` with [serverId], the open chat's id and [modelId],
/// then `terminal.read` with [path]. The first and last are a tool's word: a
/// [serverId] the account has no terminal for is refused there, and a file
/// that is not on it now cannot be opened.
@freezed
abstract class ChatFileTerminalDto with _$ChatFileTerminalDto {
  const factory ChatFileTerminalDto({
    required String serverId,
    required String path,

    /// For a document, the 1-based page to open at; null for the first.
    int? page,

    /// The model of the answer that shows it, for a terminal made per model:
    /// a window needs to look for none, also while the answer is made again.
    String? modelId,
  }) = _ChatFileTerminalDto;

  factory ChatFileTerminalDto.fromJson(Map<String, dynamic> json) =>
      _$ChatFileTerminalDtoFromJson(json);
}
