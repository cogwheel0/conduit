import 'package:freezed_annotation/freezed_annotation.dart';

part 'hermes_admin.freezed.dart';
part 'hermes_admin.g.dart';

// ---------------------------------------------------------------------------
// Scheduled agents: delivery, notices
// ---------------------------------------------------------------------------

/// One place a scheduled agent's runs can go.
@freezed
abstract class HermesDeliveryTargetDto with _$HermesDeliveryTargetDto {
  const factory HermesDeliveryTargetDto({
    /// The token Hermes stores (`local`, `telegram`, `bot-chat:<profile>`,
    /// `room:<id>@<profile>`).
    required String target,

    /// `local` (saved in Hermes), `platform` (a messaging app's home
    /// channel), `botChat`, `room` (a group chat) or `other` (shown as
    /// stored).
    @Default('other') String kind,

    /// Its name without the kind: a platform's, bot's or room's; the
    /// token itself for `other`; empty for `local`.
    @Default('') String name,

    /// False for a messaging app without a home channel: Hermes has
    /// nowhere to send.
    @Default(true) bool available,
  }) = _HermesDeliveryTargetDto;

  factory HermesDeliveryTargetDto.fromJson(Map<String, dynamic> json) =>
      _$HermesDeliveryTargetDtoFromJson(json);
}

/// Reply to `hermes.jobs.delivery`: where the connection's jobs can
/// deliver, in display order (saved in Hermes, messaging apps, bot chats,
/// group chats).
@freezed
abstract class HermesDeliveryOptions with _$HermesDeliveryOptions {
  const factory HermesDeliveryOptions({
    /// False on an API server, which lists no targets: its runs are saved
    /// in Hermes.
    @Default(false) bool available,
    @Default(<HermesDeliveryTargetDto>[]) List<HermesDeliveryTargetDto> options,
  }) = _HermesDeliveryOptions;

  factory HermesDeliveryOptions.fromJson(Map<String, dynamic> json) =>
      _$HermesDeliveryOptionsFromJson(json);
}

/// Something about a job the window says once (`HermesJobs.notices`).
@freezed
abstract class HermesJobNotice with _$HermesJobNotice {
  const factory HermesJobNotice({
    required String jobId,

    /// `stopped` (the run a Stop was sent to ended stopped),
    /// `finishedBeforeStop`, `nothingToStop`, `stopUnsupported` (the
    /// server predates Stop), `stopFailed`, or `runFailed` (a Run Now
    /// Hermes refused or that failed on its way).
    required String kind,
  }) = _HermesJobNotice;

  factory HermesJobNotice.fromJson(Map<String, dynamic> json) =>
      _$HermesJobNoticeFromJson(json);
}

// ---------------------------------------------------------------------------
// Connections
// ---------------------------------------------------------------------------

/// A saved Hermes connection. Its secrets never leave the daemon: only
/// whether they are set.
@freezed
abstract class HermesConnectionDto with _$HermesConnectionDto {
  const factory HermesConnectionDto({
    required String id,
    required String name,
    @Default('') String baseUrl,

    /// `responses` (the API server) or `desktop` (the Desktop Gateway).
    @Default('responses') String mode,

    /// `legacyToken`, `nativePkce` or `dashboardCookie`.
    @Default('legacyToken') String desktopAuthKind,
    @Default('default') String desktopProfile,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,

    /// The one Hermes is used through now.
    @Default(false) bool active,

    /// Its credentials travel unencrypted (plain HTTP to a server off this
    /// Mac).
    @Default(false) bool plainHttp,
    @Default(false) bool hasApiKey,
    @Default(false) bool hasLegacyToken,

    /// Signed in natively (a Desktop Gateway with `nativePkce`).
    @Default(false) bool desktopSignedIn,

    /// The names of the headers sent with every request to the server
    /// (Cloudflare Access and the like), in the order saved. Their values
    /// stay in the daemon.
    @Default(<String>[]) List<String> accessHeaderNames,

    /// An API server's memory key is set (else the daemon makes one).
    @Default(false) bool hasMemoryKey,

    /// The daemon holds a dashboard sign-in for the server (a Desktop
    /// Gateway with `dashboardCookie`).
    @Default(false) bool dashboardSignedIn,
  }) = _HermesConnectionDto;

  factory HermesConnectionDto.fromJson(Map<String, dynamic> json) =>
      _$HermesConnectionDtoFromJson(json);
}

/// Reply to `hermes.connections.*`: Hermes's switch and its saved
/// connections, in the order they were added.
@freezed
abstract class HermesConnections with _$HermesConnections {
  const factory HermesConnections({
    /// Hermes is turned on (whether or not a connection is usable).
    @Default(false) bool enabled,
    String? activeId,
    @Default(<HermesConnectionDto>[]) List<HermesConnectionDto> connections,

    /// Another connection can be saved (there is a limit).
    @Default(true) bool canAdd,

    /// The connection a save wrote (`hermes.connections.save`).
    String? savedId,

    /// The connection in use now, as `HermesChanged.connection` names it:
    /// what the window sends with a request bound to it.
    String? connection,
  }) = _HermesConnections;

  factory HermesConnections.fromJson(Map<String, dynamic> json) =>
      _$HermesConnectionsFromJson(json);
}

/// Params for `hermes.connections.save` and `hermes.connections.test`: a
/// connection's form. A null secret keeps the one saved for the same
/// server; an empty one clears it. Secrets never follow a connection to
/// another server.
@freezed
abstract class HermesConnectionEdit with _$HermesConnectionEdit {
  const factory HermesConnectionEdit({
    /// The connection edited; null saves a new one (the first is made the
    /// active one, the others are saved beside it).
    String? id,

    /// Null keeps the saved name; empty names it after the server.
    String? name,
    required String baseUrl,
    @Default('responses') String mode,
    @Default('legacyToken') String desktopAuthKind,
    @Default('default') String desktopProfile,
    String? apiKey,
    String? legacyToken,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,

    /// The user agreed to send this connection's credentials unencrypted
    /// (asked when the daemon refuses with `hermes.plainHttpConsent`).
    @Default(false) bool allowPlainHttp,

    /// The headers every request carries, in order; null keeps the saved
    /// ones. A refused list is `invalidParams` with `reason: accessHeader`,
    /// `issue` (`tooMany`, `invalidName`, `duplicate`, `reserved`,
    /// `tooLong`, `invalidValue`) and `header`.
    List<HermesAccessHeaderEdit>? accessHeaders,

    /// An API server's memory key (`X-Hermes-Session-Key`): null keeps the
    /// saved one, empty clears it (the daemon makes one).
    String? memoryKey,

    /// As `DirectConnectionEdit.filledWith`.
    HermesConnectionDto? filledWith,
  }) = _HermesConnectionEdit;

  factory HermesConnectionEdit.fromJson(Map<String, dynamic> json) =>
      _$HermesConnectionEditFromJson(json);
}

/// One access header in a connection's form. A saved header's value is
/// never sent to the window, so a row left as it was says which saved
/// header it keeps.
@freezed
abstract class HermesAccessHeaderEdit with _$HermesAccessHeaderEdit {
  const factory HermesAccessHeaderEdit({
    required String name,

    /// The value typed; null keeps the saved value of [savedName] (or of
    /// [name] when that is null). Saved values never follow a connection
    /// to another server.
    String? value,

    /// The saved header this row was, when it was renamed.
    String? savedName,
  }) = _HermesAccessHeaderEdit;

  factory HermesAccessHeaderEdit.fromJson(Map<String, dynamic> json) =>
      _$HermesAccessHeaderEditFromJson(json);
}

/// Reply to `hermes.connections.profiles`: the profiles a Desktop
/// Gateway offers the form's connection, as the phone's profile menu
/// lists them.
@freezed
abstract class HermesProfiles with _$HermesProfiles {
  const factory HermesProfiles({
    @Default(<String>[]) List<String> profiles,

    /// The profile the form should show: the one it had while listed,
    /// else `default`, else the first. Null when nothing was listed.
    String? selected,

    /// Why none were listed (the form keeps its profile and says so):
    /// `noUrl`, `testFirst` (credentials would go unencrypted unasked),
    /// `empty`, `signInFirst`.
    String? issue,
  }) = _HermesProfiles;

  factory HermesProfiles.fromJson(Map<String, dynamic> json) =>
      _$HermesProfilesFromJson(json);
}

/// Params naming only the Hermes connection a change is for
/// (`hermes.skills.reload`).
@freezed
abstract class HermesConnectionRef with _$HermesConnectionRef {
  const factory HermesConnectionRef({
    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): a change naming none, or another
    /// connection than the one in use, is refused.
    String? connection,
  }) = _HermesConnectionRef;

  factory HermesConnectionRef.fromJson(Map<String, dynamic> json) =>
      _$HermesConnectionRefFromJson(json);
}

/// Params for `hermes.dashboard.start`: the saved connection whose
/// dashboard sign-in opens, put in use first.
@freezed
abstract class HermesDashboardStart with _$HermesDashboardStart {
  const factory HermesDashboardStart({
    required String id,

    /// The Hermes connection in use once [id] was put in use
    /// (`HermesChanged.connection`): refused once another is in use, or
    /// when it names none.
    String? connection,
  }) = _HermesDashboardStart;

  factory HermesDashboardStart.fromJson(Map<String, dynamic> json) =>
      _$HermesDashboardStartFromJson(json);
}

/// Params for `hermes.toolsets.set`: a toolset on or off for new sessions.
@freezed
abstract class HermesToolsetToggle with _$HermesToolsetToggle {
  const factory HermesToolsetToggle({
    required String name,
    required bool enabled,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): a change naming none, or another
    /// connection than the one in use, is refused.
    String? connection,
  }) = _HermesToolsetToggle;

  factory HermesToolsetToggle.fromJson(Map<String, dynamic> json) =>
      _$HermesToolsetToggleFromJson(json);
}

/// Reply to `hermes.dashboard.start`: where a Desktop Gateway's dashboard
/// sign-in opens, for the window's browser window.
@freezed
abstract class HermesDashboardPlan with _$HermesDashboardPlan {
  const factory HermesDashboardPlan({
    /// The dashboard's own sign-in page.
    required String loginUrl,

    /// The dashboard's origin (`scheme://host[:port]`): the flow is done
    /// back there, and leaving it after the identity provider is refused.
    required String origin,

    /// False when this Mac's browser window cannot carry the connection's
    /// access headers to the dashboard (as on an iPhone): the window says
    /// so instead of opening.
    @Default(true) bool supported,
  }) = _HermesDashboardPlan;

  factory HermesDashboardPlan.fromJson(Map<String, dynamic> json) =>
      _$HermesDashboardPlanFromJson(json);
}

/// One cookie the dashboard sign-in window holds for the dashboard's host.
@freezed
abstract class HermesCookieDto with _$HermesCookieDto {
  const factory HermesCookieDto({
    required String name,
    required String value,

    /// As WebKit reports it: the host for a host-only cookie, a leading
    /// dot for a domain cookie.
    required String domain,
    @Default('/') String path,
    @Default(false) bool secure,
    @Default(false) bool httpOnly,

    /// Milliseconds since the epoch; null for a session cookie.
    int? expiresMs,
  }) = _HermesCookieDto;

  factory HermesCookieDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCookieDtoFromJson(json);
}

/// Params for `hermes.dashboard.complete`: the cookies a page the sign-in
/// window loaded on the dashboard had.
@freezed
abstract class HermesDashboardCookies with _$HermesDashboardCookies {
  const factory HermesDashboardCookies({
    /// The connection signing in.
    required String id,
    @Default(<HermesCookieDto>[]) List<HermesCookieDto> cookies,

    /// The Hermes connection in use the sign-in was started under
    /// (`HermesChanged.connection`): refused once another is in use, or
    /// when it names none.
    String? connection,

    /// The sign-in window's own id: nothing is kept once
    /// `hermes.dashboard.cancel` named it (the window closed).
    String? attempt,
  }) = _HermesDashboardCookies;

  factory HermesDashboardCookies.fromJson(Map<String, dynamic> json) =>
      _$HermesDashboardCookiesFromJson(json);
}

/// `hermes.dashboard.cancel` params: the sign-in window [attempt] closed.
@freezed
abstract class HermesDashboardCancel with _$HermesDashboardCancel {
  const factory HermesDashboardCancel({required String attempt}) =
      _HermesDashboardCancel;

  factory HermesDashboardCancel.fromJson(Map<String, dynamic> json) =>
      _$HermesDashboardCancelFromJson(json);
}

/// Reply to `hermes.dashboard.complete`.
@freezed
abstract class HermesDashboardResult with _$HermesDashboardResult {
  const factory HermesDashboardResult({
    /// The dashboard accepted the cookies as a signed-in session; they are
    /// kept. False: not signed in yet (the window keeps waiting).
    @Default(false) bool signedIn,

    /// The connections, once signed in.
    HermesConnections? connections,
  }) = _HermesDashboardResult;

  factory HermesDashboardResult.fromJson(Map<String, dynamic> json) =>
      _$HermesDashboardResultFromJson(json);
}

/// Reply to `hermes.connections.test`.
@freezed
abstract class HermesConnectionTestResult with _$HermesConnectionTestResult {
  const factory HermesConnectionTestResult({
    @Default(false) bool ok,

    /// A code the window words: `unreachable`, `unauthorized`, `invalid`,
    /// `keyRequired`.
    String? reason,

    /// The name the server suggests for the connection (its model or
    /// profile), when it reached it and offers one.
    String? suggestedName,
  }) = _HermesConnectionTestResult;

  factory HermesConnectionTestResult.fromJson(Map<String, dynamic> json) =>
      _$HermesConnectionTestResultFromJson(json);
}

/// Params for `hermes.connections.setEnabled`.
@freezed
abstract class HermesToggle with _$HermesToggle {
  const factory HermesToggle({required bool enabled}) = _HermesToggle;

  factory HermesToggle.fromJson(Map<String, dynamic> json) =>
      _$HermesToggleFromJson(json);
}

// ---------------------------------------------------------------------------
// MCP servers (a Desktop Gateway's)
// ---------------------------------------------------------------------------

/// An MCP server Hermes connects its agent to.
@freezed
abstract class HermesMcpServerDto with _$HermesMcpServerDto {
  const factory HermesMcpServerDto({
    required String name,

    /// Where it is: an HTTP address, or the command Hermes runs.
    @Default('') String description,

    /// Its tools are offered to the agent.
    @Default(true) bool enabled,

    /// How it signs in, as Hermes says (`oauth`, `bearer`), when it does.
    String? auth,

    /// Its tools, when Hermes lists them (or a test found them).
    @Default(<String>[]) List<String> tools,

    /// Which tools Hermes registers, in words, when it filters them.
    String? toolFilter,
  }) = _HermesMcpServerDto;

  factory HermesMcpServerDto.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpServerDtoFromJson(json);
}

/// Reply to `hermes.mcp.*`.
@freezed
abstract class HermesMcpServers with _$HermesMcpServers {
  const factory HermesMcpServers({
    /// The connection manages MCP servers (a Desktop Gateway).
    @Default(false) bool available,
    @Default(<HermesMcpServerDto>[]) List<HermesMcpServerDto> servers,

    /// An API key can be set on a server (Hermes 0.23 and later).
    @Default(false) bool canSetApiKey,

    /// The change this answers was made, but the servers could not be read
    /// again after it: [servers] is not the list (keep the one shown and
    /// read it again).
    @Default(false) bool listFailed,
  }) = _HermesMcpServers;

  factory HermesMcpServers.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpServersFromJson(json);
}

/// A value a catalog server asks for when it is added: kept by Hermes under
/// [name] (an environment variable), never by the daemon.
@freezed
abstract class HermesMcpCatalogCredentialDto
    with _$HermesMcpCatalogCredentialDto {
  const factory HermesMcpCatalogCredentialDto({
    required String name,

    /// What to ask for, as Hermes words it; null to ask by [name].
    String? prompt,

    /// The server cannot start without it.
    @Default(true) bool required,
  }) = _HermesMcpCatalogCredentialDto;

  factory HermesMcpCatalogCredentialDto.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpCatalogCredentialDtoFromJson(json);
}

@freezed
abstract class HermesMcpCatalogEntryDto with _$HermesMcpCatalogEntryDto {
  const factory HermesMcpCatalogEntryDto({
    required String name,
    @Default('') String description,

    /// How Hermes signs in to it (`api_key`, `oauth`, `none`); null when
    /// the catalog does not say.
    String? authType,

    /// What adding it asks for, in order; empty when nothing.
    @Default(<HermesMcpCatalogCredentialDto>[])
    List<HermesMcpCatalogCredentialDto> credentials,

    /// It can be added from here with all it needs. One that needs values
    /// this connection cannot send is listed, dimmed.
    @Default(true) bool canAdd,

    /// Read from Hermes' dashboard, whose install takes [credentials].
    @Default(false) bool fromDashboard,

    /// Signs in with OAuth once added.
    @Default(false) bool oauth,

    /// Adding it runs something on the computer Hermes runs on: a command
    /// it starts, or a setup it downloads and runs first ([hostSetup]). A
    /// server at a web address runs nothing there.
    @Default(false) bool runsOnHost,
    @Default(false) bool hostSetup,

    /// What runs, on one line in the catalog's own words (an argument with
    /// a `${…}` reference shown as `…`); null when the catalog does not say.
    String? hostCommand,
  }) = _HermesMcpCatalogEntryDto;

  factory HermesMcpCatalogEntryDto.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpCatalogEntryDtoFromJson(json);
}

/// Reply to `hermes.mcp.catalog`: the servers Hermes offers ready-made,
/// those already added left out.
@freezed
abstract class HermesMcpCatalog with _$HermesMcpCatalog {
  const factory HermesMcpCatalog({
    @Default(<HermesMcpCatalogEntryDto>[])
    List<HermesMcpCatalogEntryDto> entries,

    /// This Hermes has no catalog (1.0 removed it): offer none.
    @Default(false) bool removed,
  }) = _HermesMcpCatalog;

  factory HermesMcpCatalog.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpCatalogFromJson(json);
}

/// Params for `hermes.mcp.add`: a server of the user's own, at an HTTP
/// address or run as a command.
@freezed
abstract class HermesMcpAdd with _$HermesMcpAdd {
  const factory HermesMcpAdd({
    required String name,
    String? url,
    String? command,
    @Default(<String>[]) List<String> args,

    /// Sent as its bearer token; never kept by the daemon.
    String? apiKey,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesMcpAdd;

  factory HermesMcpAdd.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpAddFromJson(json);
}

/// Params naming an MCP server (or a catalog entry) by name.
@freezed
abstract class HermesMcpRef with _$HermesMcpRef {
  const factory HermesMcpRef({
    required String name,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesMcpRef;

  factory HermesMcpRef.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpRefFromJson(json);
}

/// Params for `hermes.mcp.addFromCatalog`: the entry of the last
/// `hermes.mcp.catalog` read, and the values it asks for (variable name to
/// what was typed). Sent once to Hermes; never kept or logged.
@freezed
abstract class HermesMcpCatalogAdd with _$HermesMcpCatalogAdd {
  const factory HermesMcpCatalogAdd({
    required String name,
    @Default(<String, String>{}) Map<String, String> credentials,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): a change naming none, or another
    /// connection than the one in use, is refused.
    String? connection,
  }) = _HermesMcpCatalogAdd;

  factory HermesMcpCatalogAdd.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpCatalogAddFromJson(json);
}

/// Reply to `hermes.mcp.addFromCatalog`.
@freezed
abstract class HermesMcpCatalogAdded with _$HermesMcpCatalogAdded {
  const factory HermesMcpCatalogAdded({
    /// The servers now, listed even when a step after the install failed.
    required HermesMcpServers servers,

    /// Hermes is still installing it in the background: it is listed, and
    /// can be signed in to, once done.
    @Default(false) bool stillInstalling,

    /// It signs in with OAuth: the window goes on to
    /// `hermes.mcp.authenticate` (which opens the browser and can take
    /// minutes). False while [stillInstalling].
    @Default(false) bool signIn,
  }) = _HermesMcpCatalogAdded;

  factory HermesMcpCatalogAdded.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpCatalogAddedFromJson(json);
}

/// Params for `hermes.mcp.setApiKey`.
@freezed
abstract class HermesMcpApiKey with _$HermesMcpApiKey {
  const factory HermesMcpApiKey({
    required String name,
    required String apiKey,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesMcpApiKey;

  factory HermesMcpApiKey.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpApiKeyFromJson(json);
}

/// Params for `hermes.mcp.setEnabled`: offer a server's tools or not.
@freezed
abstract class HermesMcpToggle with _$HermesMcpToggle {
  const factory HermesMcpToggle({
    required String name,
    required bool enabled,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesMcpToggle;

  factory HermesMcpToggle.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpToggleFromJson(json);
}

/// Reply to `hermes.mcp.test`.
@freezed
abstract class HermesMcpTestResultDto with _$HermesMcpTestResultDto {
  const factory HermesMcpTestResultDto({
    @Default(false) bool ok,
    @Default(0) int tools,
    @Default(0) int resources,
    @Default(0) int prompts,

    /// What went wrong, as Hermes says it.
    String? error,
    @Default(<String>[]) List<String> toolNames,
  }) = _HermesMcpTestResultDto;

  factory HermesMcpTestResultDto.fromJson(Map<String, dynamic> json) =>
      _$HermesMcpTestResultDtoFromJson(json);
}

/// How a change to a gateway setting ended (`hermes.gatewaySettings.set`).
enum HermesSettingOutcome {
  /// The read after it shows the value asked for.
  made,

  /// Not made: [HermesSettingChange.reason] says why.
  refused,

  /// It isn't known whether it was made; [HermesSettingChange.setting] is
  /// what the gateway holds now, or null when it couldn't be read again.
  unknown,
}

/// Why a gateway setting's change was refused, or, for an unknown one,
/// [unverified] when the gateway couldn't be read again.
enum HermesSettingReason {
  /// The gateway held another value than the one shown: nothing was sent.
  changedElsewhere,

  /// The gateway answered but kept the old value (its settings may be
  /// managed by the system it is installed with).
  notStored,

  /// The value can't be sent: a time zone the gateway doesn't list, a
  /// number out of bounds, a command list with an empty, multi-line or
  /// repeated command, or a value the setting doesn't take.
  timeZoneUnknown,
  outOfRange,
  commandInvalid,
  notAllowed,

  /// The gateway refused the request, or couldn't be read before it.
  failed,
  unverified,
}

/// A gateway setting's value: one of [flag], [number], [text] or [items],
/// or [unreadable] when what the gateway holds is not of the setting's kind.
@freezed
abstract class HermesSettingValueDto with _$HermesSettingValueDto {
  const factory HermesSettingValueDto({
    bool? flag,
    int? number,
    String? text,
    List<String>? items,
    @Default(false) bool unreadable,

    /// For an unreadable value: an opaque hash of what the gateway holds,
    /// so a change made where it was shown is refused if the gateway now
    /// holds another. Never the value itself.
    String? fingerprint,
  }) = _HermesSettingValueDto;

  factory HermesSettingValueDto.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingValueDtoFromJson(json);
}

/// One of the gateway's settings Conduit edits (its key in the gateway's
/// config, such as `approvals.mode`), with the names a choice can take.
@freezed
abstract class HermesSettingDto with _$HermesSettingDto {
  const factory HermesSettingDto({
    required String key,
    required HermesSettingValueDto value,
    @Default(<String>[]) List<String> choices,
  }) = _HermesSettingDto;

  factory HermesSettingDto.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingDtoFromJson(json);
}

/// Reply to `hermes.gatewaySettings.get`: the connection in use's gateway
/// settings, in the order they are shown. Unavailable on an API server.
@freezed
abstract class HermesSettingsDto with _$HermesSettingsDto {
  const factory HermesSettingsDto({
    @Default(false) bool available,
    @Default(<HermesSettingDto>[]) List<HermesSettingDto> settings,
  }) = _HermesSettingsDto;

  factory HermesSettingsDto.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingsDtoFromJson(json);
}

/// Params for `hermes.gatewaySettings.set`: set [key] to [value] if the
/// gateway still holds [seen], the value shown when it was changed. A list
/// is sent whole.
@freezed
abstract class HermesSettingSet with _$HermesSettingSet {
  const factory HermesSettingSet({
    required String key,
    required HermesSettingValueDto value,
    required HermesSettingValueDto seen,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused when none, or once another is
    /// in use.
    String? connection,
  }) = _HermesSettingSet;

  factory HermesSettingSet.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingSetFromJson(json);
}

/// Reply to `hermes.gatewaySettings.set`: the outcome, decided from a read
/// of the gateway made after the change, and that read's setting.
@freezed
abstract class HermesSettingChange with _$HermesSettingChange {
  const factory HermesSettingChange({
    required HermesSettingOutcome outcome,
    HermesSettingReason? reason,
    HermesSettingDto? setting,
  }) = _HermesSettingChange;

  factory HermesSettingChange.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingChangeFromJson(json);
}

/// A model as a Hermes gateway names it: its provider's slug and its id.
@freezed
abstract class HermesGatewayModelChoiceDto with _$HermesGatewayModelChoiceDto {
  const factory HermesGatewayModelChoiceDto({
    required String provider,
    required String model,
  }) = _HermesGatewayModelChoiceDto;

  factory HermesGatewayModelChoiceDto.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayModelChoiceDtoFromJson(json);
}

/// A model a Hermes gateway offers (from providers it has set up), with
/// what it says of it.
@freezed
abstract class HermesGatewayModelOptionDto with _$HermesGatewayModelOptionDto {
  const factory HermesGatewayModelOptionDto({
    required HermesGatewayModelChoiceDto choice,
    required String name,

    /// Its provider's name as the gateway gives it, else the provider's
    /// slug.
    required String providerName,

    /// Whether it takes a reasoning effort; null when the gateway doesn't
    /// say.
    bool? reasoning,

    /// Whether it offers a faster, dearer tier.
    @Default(false) bool fast,
  }) = _HermesGatewayModelOptionDto;

  factory HermesGatewayModelOptionDto.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayModelOptionDtoFromJson(json);
}

/// Reply to `hermes.gatewayModel.get`: the connection in use's default
/// model, the models it offers and the context length it detects for the
/// default. Unavailable on an API server.
@freezed
abstract class HermesGatewayModelDto with _$HermesGatewayModelDto {
  const factory HermesGatewayModelDto({
    @Default(false) bool available,

    /// Null when the gateway has none.
    HermesGatewayModelChoiceDto? current,
    @Default(<HermesGatewayModelOptionDto>[])
    List<HermesGatewayModelOptionDto> options,

    /// Null when the gateway couldn't tell.
    int? detectedContextLength,
  }) = _HermesGatewayModelDto;

  factory HermesGatewayModelDto.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayModelDtoFromJson(json);
}

/// How a change of a Hermes gateway's default model ended
/// (`hermes.gatewayModel.set`).
enum HermesModelChangeOutcome {
  /// The read after it shows the model asked for.
  made,

  /// Not made: [HermesGatewayModelChange.reason] says why.
  refused,

  /// It isn't known whether it was made.
  unknown,

  /// Nothing was written: the gateway asks for a confirmation first
  /// ([HermesGatewayModelChange.warning]). Answered yes, the same pick is
  /// sent again with `confirmed`.
  confirm,
}

/// Why a change of the default model was refused, or, for an unknown one,
/// [unverified] when the gateway couldn't be read again.
enum HermesModelChangeReason {
  /// The default wasn't the one shown: nothing was sent.
  changedElsewhere,

  /// The gateway answered but kept the old model.
  notStored,

  /// The gateway refused the pick, or held a confirmed pick again.
  rejected,

  /// The gateway runs older code than its checkout and must be restarted
  /// before its model can be changed. Nothing was written.
  restartRequired,

  /// The setting is fixed where the gateway's configuration is managed.
  locked,

  /// The gateway refused the request, or couldn't be asked first.
  failed,
  unverified,
}

/// Params for `hermes.gatewayModel.set`: make [choice] the default model if
/// the gateway's default is still [seen] (null: it had none).
@freezed
abstract class HermesGatewayModelSet with _$HermesGatewayModelSet {
  const factory HermesGatewayModelSet({
    required HermesGatewayModelChoiceDto choice,
    HermesGatewayModelChoiceDto? seen,

    /// The user said yes to the gateway's confirmation for [choice].
    @Default(false) bool confirmed,

    /// The Hermes connection the request was made under: refused when none,
    /// or once another is in use.
    String? connection,
  }) = _HermesGatewayModelSet;

  factory HermesGatewayModelSet.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayModelSetFromJson(json);
}

/// Reply to `hermes.gatewayModel.set`: the outcome, decided from a read
/// made after the change, and what the gateway reported with it.
@freezed
abstract class HermesGatewayModelChange with _$HermesGatewayModelChange {
  const factory HermesGatewayModelChange({
    required HermesModelChangeOutcome outcome,
    HermesModelChangeReason? reason,

    /// The default as read after the change (or before it, when refused
    /// unsent); null when no read came or the gateway has none.
    HermesGatewayModelChoiceDto? current,

    /// With [HermesModelChangeOutcome.confirm]: the gateway's own words,
    /// cleaned and bounded, shown as plain text.
    String? warning,

    /// Background tasks still pinned to another provider.
    @Default(<String>[]) List<String> staleTasks,

    /// Tools the gateway now routes through Nous.
    @Default(<String>[]) List<String> routedTools,

    /// A note the gateway gave with the change, cleaned and bounded.
    String? notice,
  }) = _HermesGatewayModelChange;

  factory HermesGatewayModelChange.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayModelChangeFromJson(json);
}

/// Reply to `hermes.gatewayFallbacks.get`: the models a Hermes gateway
/// tries, in order, when its default model fails. Only each entry's
/// provider and model: what else an entry holds (its key, endpoint, wire)
/// never leaves core. Unavailable on an API server.
@freezed
abstract class HermesGatewayFallbacksDto with _$HermesGatewayFallbacksDto {
  const factory HermesGatewayFallbacksDto({
    @Default(false) bool available,
    @Default(<HermesGatewayModelChoiceDto>[])
    List<HermesGatewayModelChoiceDto> entries,

    /// Entries of the gateway's older `fallback_model` setting that it
    /// still tries after [entries] and that none of them names: shown,
    /// not edited.
    @Default(<HermesGatewayModelChoiceDto>[])
    List<HermesGatewayModelChoiceDto> legacy,
  }) = _HermesGatewayFallbacksDto;

  factory HermesGatewayFallbacksDto.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayFallbacksDtoFromJson(json);
}

/// A row of a changed fallback list: the entry shown at place [from]
/// (with everything it holds), or a model [added] to the list. Exactly
/// one is set.
@freezed
abstract class HermesFallbackRowDto with _$HermesFallbackRowDto {
  const factory HermesFallbackRowDto({
    int? from,
    HermesGatewayModelChoiceDto? added,
  }) = _HermesFallbackRowDto;

  factory HermesFallbackRowDto.fromJson(Map<String, dynamic> json) =>
      _$HermesFallbackRowDtoFromJson(json);
}

/// Params for `hermes.gatewayFallbacks.set`: write the list [rows] make of
/// the one shown ([seen]), if the gateway still holds that list, for the
/// connection named [connection] (refused when none or another is in use).
@freezed
abstract class HermesGatewayFallbacksSet with _$HermesGatewayFallbacksSet {
  const factory HermesGatewayFallbacksSet({
    @Default(<HermesGatewayModelChoiceDto>[])
    List<HermesGatewayModelChoiceDto> seen,
    @Default(<HermesFallbackRowDto>[]) List<HermesFallbackRowDto> rows,
    String? connection,
  }) = _HermesGatewayFallbacksSet;

  factory HermesGatewayFallbacksSet.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayFallbacksSetFromJson(json);
}

/// How `hermes.gatewayFallbacks.set` ended, decided from a read made
/// after it ([HermesSettingOutcome] and [HermesSettingReason] as for a
/// gateway setting).
@freezed
abstract class HermesGatewayFallbacksChange
    with _$HermesGatewayFallbacksChange {
  const factory HermesGatewayFallbacksChange({
    required HermesSettingOutcome outcome,
    HermesSettingReason? reason,

    /// The list as read after the change (or before it, when refused
    /// unsent after a read); null when none came.
    HermesGatewayFallbacksDto? current,
  }) = _HermesGatewayFallbacksChange;

  factory HermesGatewayFallbacksChange.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayFallbacksChangeFromJson(json);
}

/// What a background task of a Hermes gateway uses, as shown: a model
/// ([choice]; null is the main model) and an effort ([effort]; null is the
/// main model's). Only a provider, a model and an effort: what else the
/// task's slot holds (its key, endpoint, wire) never leaves core.
@freezed
abstract class HermesTaskRouteDto with _$HermesTaskRouteDto {
  const factory HermesTaskRouteDto({
    HermesGatewayModelChoiceDto? choice,
    String? effort,
  }) = _HermesTaskRouteDto;

  factory HermesTaskRouteDto.fromJson(Map<String, dynamic> json) =>
      _$HermesTaskRouteDtoFromJson(json);
}

/// A background task of a Hermes gateway: Hermes's name for it ([task]),
/// a plugin's label for its own task (cleaned; null for a built-in, which
/// the app names), and the task a plugin's task follows while it uses the
/// main model ([inheritsFrom]).
@freezed
abstract class HermesGatewayTaskDto with _$HermesGatewayTaskDto {
  const factory HermesGatewayTaskDto({
    required String task,
    String? label,
    @Default(false) bool plugin,
    String? inheritsFrom,
    @Default(HermesTaskRouteDto()) HermesTaskRouteDto route,

    /// Whether it uses what it uses on the main model: no model of its own
    /// and the effort Hermes ships for it. Use Main Model for All changes a
    /// task only when not.
    @Default(true) bool onMainRoute,
  }) = _HermesGatewayTaskDto;

  factory HermesGatewayTaskDto.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayTaskDtoFromJson(json);
}

/// Reply to `hermes.gatewayTasks.get`: the gateway's background tasks, in
/// its order. Unavailable on an API server.
@freezed
abstract class HermesGatewayTasksDto with _$HermesGatewayTasksDto {
  const factory HermesGatewayTasksDto({
    @Default(false) bool available,
    @Default(<HermesGatewayTaskDto>[]) List<HermesGatewayTaskDto> tasks,
  }) = _HermesGatewayTasksDto;

  factory HermesGatewayTasksDto.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayTasksDtoFromJson(json);
}

/// Params for `hermes.gatewayTasks.set`: make [task] use [target] where it
/// showed [seen] ([confirmed]: after the gateway asked, and Yes was said),
/// for the connection named [connection] (refused when none or another is
/// in use).
@freezed
abstract class HermesGatewayTaskSet with _$HermesGatewayTaskSet {
  const factory HermesGatewayTaskSet({
    required String task,
    @Default(HermesTaskRouteDto()) HermesTaskRouteDto target,
    @Default(HermesTaskRouteDto()) HermesTaskRouteDto seen,
    @Default(false) bool confirmed,
    String? connection,
  }) = _HermesGatewayTaskSet;

  factory HermesGatewayTaskSet.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayTaskSetFromJson(json);
}

/// Params for `hermes.gatewayTasks.useMainForAll`: make every task use
/// the main model, if the tasks are still the ones shown ([seen], each
/// with its route), for the connection named [connection].
@freezed
abstract class HermesGatewayTasksReset with _$HermesGatewayTasksReset {
  const factory HermesGatewayTasksReset({
    @Default(<HermesGatewayTaskDto>[]) List<HermesGatewayTaskDto> seen,
    String? connection,
  }) = _HermesGatewayTasksReset;

  factory HermesGatewayTasksReset.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayTasksResetFromJson(json);
}

/// How a change of the background tasks ended, decided from a read made
/// after it ([HermesModelChangeOutcome] and [HermesModelChangeReason] as
/// for the default model).
@freezed
abstract class HermesGatewayTasksChange with _$HermesGatewayTasksChange {
  const factory HermesGatewayTasksChange({
    required HermesModelChangeOutcome outcome,
    HermesModelChangeReason? reason,

    /// The tasks as read after the change (or before it, when refused
    /// unsent after a read); null when none came.
    HermesGatewayTasksDto? current,

    /// With `HermesModelChangeOutcome.confirm`: the gateway's own words,
    /// cleaned and bounded, shown as plain text.
    String? warning,
  }) = _HermesGatewayTasksChange;

  factory HermesGatewayTasksChange.fromJson(Map<String, dynamic> json) =>
      _$HermesGatewayTasksChangeFromJson(json);
}
