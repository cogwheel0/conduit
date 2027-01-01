import 'package:freezed_annotation/freezed_annotation.dart';

import 'hermes_admin.dart';
import 'hermes_rooms.dart';

part 'hermes.freezed.dart';
part 'hermes.g.dart';

/// The Hermes Agent connection as settings show it. Secrets are never
/// sent back, only whether they are set.
@freezed
abstract class HermesSettings with _$HermesSettings {
  const factory HermesSettings({
    @Default(false) bool enabled,
    @Default('') String baseUrl,

    /// `responses` (the API server, with a key) or `desktop` (the
    /// desktop gateway).
    @Default('responses') String mode,
    @Default(false) bool hasApiKey,

    /// The long-term memory key; made on first use when unset.
    @Default(false) bool hasSessionKey,
    @Default('default') String desktopProfile,

    /// `legacyToken`, `nativePkce` or `dashboardCookie`.
    @Default('legacyToken') String desktopAuthKind,
    @Default(false) bool desktopSignedIn,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,

    /// Whether it is on and has what it needs to be used.
    @Default(false) bool usable,
  }) = _HermesSettings;

  factory HermesSettings.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingsFromJson(json);
}

/// Params for `hermes.saveSettings` and `hermes.test`. A null secret keeps
/// the one stored; an empty one clears it.
@freezed
abstract class HermesSettingsEdit with _$HermesSettingsEdit {
  const factory HermesSettingsEdit({
    @Default(true) bool enabled,
    required String baseUrl,
    @Default('responses') String mode,
    String? apiKey,
    String? sessionKey,
    @Default('default') String desktopProfile,
    @Default('legacyToken') String desktopAuthKind,

    /// A Desktop Gateway's legacy session token (`desktopAuthKind`
    /// `legacyToken`, and what a loopback gateway asks for whatever the
    /// kind). As the other secrets: null keeps it, empty clears it.
    String? legacyToken,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,

    /// Saved by onboarding's Hermes choice: Hermes becomes the backend the
    /// app is used through, as the phone's chooser makes it on "Finish
    /// setup" (saved, turned on and chosen together, or none of them).
    /// Saved from settings, Hermes joins the backend already in use.
    @Default(false) bool onboarding,

    /// The user agreed to send the credentials to [baseUrl] unencrypted,
    /// asked when the daemon refuses with `invalidParams` and `reason:
    /// plainHttpConsent`. A save keeps it for that address; a test uses it
    /// once.
    @Default(false) bool allowPlainHttp,
  }) = _HermesSettingsEdit;

  factory HermesSettingsEdit.fromJson(Map<String, dynamic> json) =>
      _$HermesSettingsEditFromJson(json);
}

/// Reply to `hermes.test`.
@freezed
abstract class HermesTestResult with _$HermesTestResult {
  const factory HermesTestResult({
    @Default(false) bool ok,

    /// A code the window words: `unreachable`, `unauthorized`, `invalid`.
    String? reason,
  }) = _HermesTestResult;

  factory HermesTestResult.fromJson(Map<String, dynamic> json) =>
      _$HermesTestResultFromJson(json);
}

/// What the connected Hermes server can do.
@freezed
abstract class HermesCapabilitiesDto with _$HermesCapabilitiesDto {
  const factory HermesCapabilitiesDto({
    @Default(false) bool runApproval,
    @Default(false) bool skills,
    @Default(false) bool toolsets,
    @Default(false) bool jobs,
    @Default(false) bool jobsAdmin,
    @Default(false) bool sessions,
    @Default(false) bool inputImages,
    @Default(false) bool inputFiles,
  }) = _HermesCapabilitiesDto;

  factory HermesCapabilitiesDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCapabilitiesDtoFromJson(json);
}

/// Reply to `hermes.status`.
@freezed
abstract class HermesStatus with _$HermesStatus {
  const factory HermesStatus({
    @Default(false) bool configured,
    @Default(false) bool reachable,
    @Default(HermesCapabilitiesDto()) HermesCapabilitiesDto capabilities,

    /// The server's detailed health, as it reports it: sessions, agents,
    /// resources.
    @Default(<String, dynamic>{}) Map<String, dynamic> details,

    /// The Hermes connection this answer is for: a new value whenever the
    /// connection changes (see [HermesChanged.connection]).
    String? connection,
  }) = _HermesStatus;

  factory HermesStatus.fromJson(Map<String, dynamic> json) =>
      _$HermesStatusFromJson(json);
}

/// `hermes.changed`: the connection, its settings or what it lists changed.
@freezed
abstract class HermesChanged with _$HermesChanged {
  const factory HermesChanged({
    /// The Hermes connection in use now, as the daemon names it: an opaque
    /// value, new whenever the connection changes, never the same across two
    /// daemon runs. A request sent with another value (`connection` on the
    /// Hermes requests that take it) is refused with `sessionExpired`, and
    /// an answer or event carrying another value belongs to the last
    /// connection.
    String? connection,
  }) = _HermesChanged;

  factory HermesChanged.fromJson(Map<String, dynamic> json) =>
      _$HermesChangedFromJson(json);
}

/// A Hermes session, as the sidebar lists it. Opened as a chat with
/// [chatId].
@freezed
abstract class HermesSessionDto with _$HermesSessionDto {
  const factory HermesSessionDto({
    required String id,
    required String chatId,
    @Default('') String title,
    String? preview,

    /// What a list names it, by the phone's rule (`hermesSessionListTitle`):
    /// its title, else its preview's first line. Null with neither: the
    /// window's own word for an untitled chat.
    String? listTitle,
    int? updatedAtMs,

    /// Kept at the top of the list, however old.
    @Default(false) bool pinned,

    /// Set aside in the list's Archived row.
    @Default(false) bool archived,

    /// Hidden from every list: only Hidden Chats reaches it.
    @Default(false) bool hidden,

    /// The Hermes app that started it, as Hermes names it (`api_server`,
    /// `cli`, `telegram`, ...), when Hermes says.
    String? source,

    /// A reply is being written in it now.
    @Default(false) bool running,

    /// Has news since it was last read, as the gateway keeps it for every
    /// app. Null where the gateway keeps no read state: Mark as Read and
    /// Mark as Unread are not offered.
    bool? unread,

    /// The gateway it was read from: a change to it is asked with this, so
    /// that a session of the same id on another is never the one changed. An
    /// opaque value of its own, not `HermesChanged.connection`: it stays the
    /// same while that gateway is used, and when it is used again.
    String? connection,
  }) = _HermesSessionDto;

  factory HermesSessionDto.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionDtoFromJson(json);
}

/// Reply to `hermes.markAllRead`.
@freezed
abstract class HermesMarkedAllRead with _$HermesMarkedAllRead {
  const factory HermesMarkedAllRead({
    /// The sessions as they are after it.
    required HermesSessions sessions,

    /// Sessions with news the gateway would not mark read: they keep their
    /// mark.
    @Default(0) int notMarked,
  }) = _HermesMarkedAllRead;

  factory HermesMarkedAllRead.fromJson(Map<String, dynamic> json) =>
      _$HermesMarkedAllReadFromJson(json);
}

/// Reply to `hermes.sessions`.
@freezed
abstract class HermesSessions with _$HermesSessions {
  const factory HermesSessions({
    /// Pinned first, then the rest, newest first.
    @Default(<HermesSessionDto>[]) List<HermesSessionDto> sessions,

    /// The archived sessions, newest first.
    @Default(<HermesSessionDto>[]) List<HermesSessionDto> archived,

    /// The archived sessions could not be read: the Archived row says so,
    /// with Try Again. The conversations are listed all the same.
    @Default(false) bool archivedFailed,

    /// How many scheduled agents' runs the lists leave out while Show
    /// Scheduled Runs is off (pinned ones are listed): the list says so,
    /// with Show.
    @Default(0) int hiddenScheduledRuns,

    /// The conversations that are not pinned, by project, in the order to show
    /// them in. Any in no group here stand above them: nobody knows yet where they
    /// belong. Null: the list is not grouped.
    List<HermesProjectGroupDto>? projects,

    /// Group by Project (`AppSettings.hermesGroupByProject`) can be offered: the
    /// connection is a Desktop Gateway.
    @Default(false) bool canGroupByProject,

    /// It is on, and this gateway is too old to say which project a chat is in.
    @Default(false) bool projectsTooOld,
  }) = _HermesSessions;

  factory HermesSessions.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionsFromJson(json);
}

/// One project's conversations in the Hermes list.
@freezed
abstract class HermesProjectGroupDto with _$HermesProjectGroupDto {
  const factory HermesProjectGroupDto({
    /// Hermes's id, by which a window keeps the group closed. Null for the
    /// conversations in no project.
    String? id,

    /// Its name; empty for the conversations in none, which the window names.
    @Default('') String name,

    /// `#rrggbb`, where somebody chose one.
    String? color,

    /// One of its conversations is unread.
    @Default(false) bool unread,

    /// Its conversations, newest first ([HermesSessionDto.id]).
    @Default(<String>[]) List<String> sessionIds,
  }) = _HermesProjectGroupDto;

  factory HermesProjectGroupDto.fromJson(Map<String, dynamic> json) =>
      _$HermesProjectGroupDtoFromJson(json);
}

/// Params naming a Hermes session, job, or anything else by id.
@freezed
abstract class HermesRef with _$HermesRef {
  const factory HermesRef({required String id}) = _HermesRef;

  factory HermesRef.fromJson(Map<String, dynamic> json) =>
      _$HermesRefFromJson(json);
}

/// Params for `hermes.deleteSession` and `hermes.forkSession`.
@freezed
abstract class HermesSessionRef with _$HermesSessionRef {
  const factory HermesSessionRef({
    required String id,

    /// As [HermesSessionDto.connection], of the row the change was asked
    /// on: refused once another gateway is in use. A delete, which can't
    /// be undone, is refused without one.
    String? connection,
  }) = _HermesSessionRef;

  factory HermesSessionRef.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionRefFromJson(json);
}

/// Params naming a scheduled job by id, for an action on the connection
/// in use (`hermes.runJob`, `hermes.deleteJob`, `hermes.jobs.runs`).
@freezed
abstract class HermesJobRef with _$HermesJobRef {
  const factory HermesJobRef({
    required String id,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesJobRef;

  factory HermesJobRef.fromJson(Map<String, dynamic> json) =>
      _$HermesJobRefFromJson(json);
}

/// Params of `hermes.jobs.stop`.
@freezed
abstract class HermesJobStop with _$HermesJobStop {
  const factory HermesJobStop({
    required String id,

    /// The run to stop: the pressed row's [HermesJobDto.runId]. Once it has
    /// ended, a later run is left alone. Null when the row had none:
    /// whichever run is live is stopped.
    String? run,

    /// As [HermesJobRef.connection].
    String? connection,
  }) = _HermesJobStop;

  factory HermesJobStop.fromJson(Map<String, dynamic> json) =>
      _$HermesJobStopFromJson(json);
}

/// Params of `hermes.signIn`: the connection the sign-in is for.
@freezed
abstract class HermesSignInRequest with _$HermesSignInRequest {
  const factory HermesSignInRequest({
    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`, or the one an activation answered
    /// with): refused once another is in use. Null from an older window,
    /// not checked.
    String? connection,
  }) = _HermesSignInRequest;

  factory HermesSignInRequest.fromJson(Map<String, dynamic> json) =>
      _$HermesSignInRequestFromJson(json);
}

/// Params for `hermes.renameSession`.
@freezed
abstract class HermesRename with _$HermesRename {
  const factory HermesRename({
    required String id,
    required String title,

    /// As [HermesSessionRef.connection]. Null: not checked.
    String? connection,
  }) = _HermesRename;

  factory HermesRename.fromJson(Map<String, dynamic> json) =>
      _$HermesRenameFromJson(json);
}

/// Params for `hermes.sessions.update`: the flags to change on session
/// [id]; a null one stays as it is. Archiving or hiding a pinned session
/// unpins it, as on a phone.
@freezed
abstract class HermesSessionUpdate with _$HermesSessionUpdate {
  const factory HermesSessionUpdate({
    required String id,
    bool? pinned,
    bool? archived,
    bool? hidden,

    /// Mark as Unread (true) or Mark as Read (false), kept on the gateway.
    bool? unread,

    /// As [HermesSessionRef.connection]. Null: not checked.
    String? connection,
  }) = _HermesSessionUpdate;

  factory HermesSessionUpdate.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionUpdateFromJson(json);
}

/// Params for `hermes.sessions.search`: the gateway's full-text search of
/// its sessions, by id first, then the messages' text.
@freezed
abstract class HermesSessionSearch with _$HermesSessionSearch {
  const factory HermesSessionSearch({
    required String query,
    @Default(20) int limit,

    /// Search as the phone's list does: where the gateway cannot search (no
    /// search, or unreachable), answer with the listed sessions whose titles
    /// hold [query] and say so in [HermesSessionSearchResults.titlesOnly];
    /// and leave out the sessions this device hid.
    @Default(false) bool matchTitles,
  }) = _HermesSessionSearch;

  factory HermesSessionSearch.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionSearchFromJson(json);
}

/// One conversation a Hermes session search found.
@freezed
abstract class HermesSessionSearchHitDto with _$HermesSessionSearchHitDto {
  const factory HermesSessionSearchHitDto({
    /// The session to open: the conversation's latest, when Hermes carried
    /// it on in another after compressing it.
    required String sessionId,
    required String chatId,
    @Default('') String title,

    /// The words around the match, as the gateway's index produced them.
    String? snippet,
    int? updatedAtMs,

    /// Set aside in the list's Archived row: its menu offers Unarchive.
    @Default(false) bool archived,

    /// As [HermesSessionDto.connection].
    String? connection,
  }) = _HermesSessionSearchHitDto;

  factory HermesSessionSearchHitDto.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionSearchHitDtoFromJson(json);
}

/// Reply to `hermes.sessions.search`.
@freezed
abstract class HermesSessionSearchResults with _$HermesSessionSearchResults {
  const factory HermesSessionSearchResults({
    @Default(<HermesSessionSearchHitDto>[])
    List<HermesSessionSearchHitDto> hits,

    /// False when no Hermes connection in use can search its sessions (none
    /// is set up, or its gateway has no search): the hits say nothing,
    /// unless [titlesOnly] says they are title matches.
    @Default(false) bool offered,

    /// Set when [HermesSessionSearch.matchTitles] was asked and the hits
    /// are the listed sessions whose titles match, and why: the gateway
    /// has no search, or could not be reached.
    HermesSearchTitlesOnly? titlesOnly,
  }) = _HermesSessionSearchResults;

  factory HermesSessionSearchResults.fromJson(Map<String, dynamic> json) =>
      _$HermesSessionSearchResultsFromJson(json);
}

/// Why a Hermes session search matched titles only.
enum HermesSearchTitlesOnly {
  /// The connection has no session search.
  noServerSearch,

  /// The gateway's search could not be reached.
  unreachable,
}

/// One checkpoint of a Hermes chat's working directory, which the gateway
/// takes before the agent changes files.
@freezed
abstract class HermesCheckpointDto with _$HermesCheckpointDto {
  const factory HermesCheckpointDto({
    required String hash,
    int? takenAtMs,

    /// Why it was taken, as Hermes wrote it.
    @Default('') String message,
  }) = _HermesCheckpointDto;

  factory HermesCheckpointDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCheckpointDtoFromJson(json);
}

/// Reply to `hermes.rollback.list`: a Hermes chat's checkpoints, newest
/// first.
@freezed
abstract class HermesCheckpointList with _$HermesCheckpointList {
  const factory HermesCheckpointList({
    /// The gateway takes checkpoints (`checkpoints.enabled` in its config).
    @Default(false) bool enabled,
    @Default(<HermesCheckpointDto>[]) List<HermesCheckpointDto> checkpoints,
  }) = _HermesCheckpointList;

  factory HermesCheckpointList.fromJson(Map<String, dynamic> json) =>
      _$HermesCheckpointListFromJson(json);
}

/// Params for `hermes.rollback.list`: Hermes chat [chatId]'s checkpoints,
/// on the connection the window shows them for.
@freezed
abstract class HermesCheckpointsQuery with _$HermesCheckpointsQuery {
  const factory HermesCheckpointsQuery({
    required String chatId,

    /// The Hermes connection the window asks under
    /// (`HermesChanged.connection`): refused once it is another.
    String? connection,
  }) = _HermesCheckpointsQuery;

  factory HermesCheckpointsQuery.fromJson(Map<String, dynamic> json) =>
      _$HermesCheckpointsQueryFromJson(json);
}

/// Params for `hermes.rollback.diff` and `hermes.rollback.restore`.
@freezed
abstract class HermesCheckpointRef with _$HermesCheckpointRef {
  const factory HermesCheckpointRef({
    required String chatId,
    required String hash,

    /// The Hermes connection the checkpoint was shown for. A restore
    /// changes files on that connection's machine: it is refused without
    /// one, and once the connection in use is another.
    String? connection,
  }) = _HermesCheckpointRef;

  factory HermesCheckpointRef.fromJson(Map<String, dynamic> json) =>
      _$HermesCheckpointRefFromJson(json);
}

/// Reply to `hermes.rollback.diff`: what a restore of the checkpoint would
/// change in the working directory on the gateway's machine.
@freezed
abstract class HermesCheckpointDiffDto with _$HermesCheckpointDiffDto {
  const factory HermesCheckpointDiffDto({
    /// The summary of changed files (`git diff --stat`).
    @Default('') String stat,

    /// The diff, as much of it as Hermes sends (4,000 characters).
    @Default('') String diff,

    /// The files the summary names: what a restore puts back.
    @Default(<String>[]) List<String> files,
  }) = _HermesCheckpointDiffDto;

  factory HermesCheckpointDiffDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCheckpointDiffDtoFromJson(json);
}

/// Reply to `hermes.rollback.restore`.
@freezed
abstract class HermesCheckpointRestored with _$HermesCheckpointRestored {
  const factory HermesCheckpointRestored({
    @Default(false) bool success,

    /// Why it failed, as Hermes said.
    String? error,
    @Default(<String>[]) List<String> restoredFiles,

    /// Files edited by hand since the checkpoint, left as they are.
    @Default(<String>[]) List<String> skippedUserEdits,

    /// Messages the restore also took off the chat (the turn that made the
    /// changes).
    @Default(0) int historyRemoved,

    /// The chat shows the transcript the restore left. False when the
    /// gateway restored and took turns off, but the chat could not be read
    /// again: its earlier copy is no longer shown as current.
    @Default(true) bool refreshed,
  }) = _HermesCheckpointRestored;

  factory HermesCheckpointRestored.fromJson(Map<String, dynamic> json) =>
      _$HermesCheckpointRestoredFromJson(json);
}

/// Params for `hermes.sessions.continue`: a read-only session's chat
/// [chatId], continued in a session this app owns.
@freezed
abstract class HermesContinue with _$HermesContinue {
  const factory HermesContinue({
    required String chatId,

    /// Continue in a Copy: a new session with the chat's messages, which
    /// leaves the other app's chat alone. Otherwise Continue Here: Hermes's
    /// fork, after which the other app starts a new chat on its next
    /// message.
    @Default(false) bool copy,
  }) = _HermesContinue;

  factory HermesContinue.fromJson(Map<String, dynamic> json) =>
      _$HermesContinueFromJson(json);
}

/// Params for `hermes.history.branch`: a new session with Hermes chat
/// [chatId] up to the end of reply [messageId]'s turn.
@freezed
abstract class HermesBranch with _$HermesBranch {
  const factory HermesBranch({
    required String chatId,
    required String messageId,
  }) = _HermesBranch;

  factory HermesBranch.fromJson(Map<String, dynamic> json) =>
      _$HermesBranchFromJson(json);
}

/// What a Hermes session's chat is, beside its messages
/// (`ChatDetail.hermes`).
@freezed
abstract class HermesChatDto with _$HermesChatDto {
  const factory HermesChatDto({
    required String sessionId,

    /// Another Hermes app owns the session and Hermes refuses this app's
    /// turns in it: it is read here, and continued in a session of this
    /// app's (`hermes.sessions.continue`).
    @Default(false) bool readOnly,

    /// The app that owns it, by name ("Hermes CLI", "Telegram"), or empty
    /// when Hermes did not say.
    @Default('') String owner,

    /// The bot whose Bot Chat it is: the chat is titled with the bot, and
    /// its replies carry the bot's name and face.
    HermesBotDto? bot,
  }) = _HermesChatDto;

  factory HermesChatDto.fromJson(Map<String, dynamic> json) =>
      _$HermesChatDtoFromJson(json);
}

/// The cadences core reads in a Hermes job's cron schedule (the core's
/// `HermesCadenceKind`).
enum HermesCadenceKind {
  none,
  everyMinute,
  everyMinutes,
  everyHour,
  everyHours,
  daily,
  weekdays,
  weekends,
  weekly,
  monthly,
}

/// A Hermes job's schedule, read (the core's `HermesCadence`), for the
/// window to word in its own language.
@freezed
abstract class HermesCadenceDto with _$HermesCadenceDto {
  const factory HermesCadenceDto({
    required HermesCadenceKind kind,

    /// The step of `everyMinutes` and `everyHours`.
    int? every,

    /// The time's hour, 0–23.
    int? hour,

    /// The time's minute, 0–59; for the hourly kinds, the minute past the
    /// hour.
    int? minute,

    /// `weekly`'s day: 0 is Sunday, 6 Saturday.
    int? weekday,

    /// `monthly`'s day of the month, 1–31.
    int? day,
  }) = _HermesCadenceDto;

  factory HermesCadenceDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCadenceDtoFromJson(json);
}

/// A scheduled agent.
@freezed
abstract class HermesJobDto with _$HermesJobDto {
  const factory HermesJobDto({
    required String id,
    String? name,
    @Default('') String prompt,

    /// Cron, or Hermes's own words for it (`every 1h`).
    @Default('') String schedule,

    /// [schedule] as data, when core could read it; else it is shown as
    /// written.
    HermesCadenceDto? cadence,
    @Default(true) bool enabled,
    String? lastStatus,
    String? lastError,
    int? lastRunAtMs,
    int? nextRunAtMs,

    /// Hermes's own word for where the job is (`scheduled`, `paused`,
    /// `completed`), when it says.
    String? state,

    /// Where each run goes, in the stored order (a Desktop Gateway's; an
    /// API server's runs are saved in Hermes).
    @Default(<HermesDeliveryTargetDto>[])
    List<HermesDeliveryTargetDto> deliver,

    /// Why the last run's delivery failed, when it did.
    String? lastDeliveryError,

    /// Runs missed while Hermes was not running: `default` (Hermes's
    /// policy), `runOnce` or `skip`.
    @Default('default') String catchUp,

    /// A run is in flight, or a Run Now is waiting for its run.
    @Default(false) bool running,

    /// The run in flight, by the id a Stop names ([HermesJobStop.run]). Null
    /// when none is, or a Run Now's is not listed yet.
    String? runId,

    /// A Stop was sent and the run has not ended yet.
    @Default(false) bool stopping,

    /// The last run was stopped: why (empty when Hermes gave no reason).
    /// Null when it was not stopped.
    String? lastCancelReason,

    /// Where runs go could be read: false when the stored routes could not
    /// be (then [deliver] is empty and no edit may replace them).
    @Default(true) bool deliveryKnown,
  }) = _HermesJobDto;

  factory HermesJobDto.fromJson(Map<String, dynamic> json) =>
      _$HermesJobDtoFromJson(json);
}

/// Reply to `hermes.jobs`.
@freezed
abstract class HermesJobs with _$HermesJobs {
  const factory HermesJobs({
    @Default(<HermesJobDto>[]) List<HermesJobDto> jobs,

    /// The server lets jobs be created and changed (its `jobs_admin`):
    /// otherwise the list is read-only.
    @Default(true) bool writable,

    /// A Desktop Gateway: jobs have delivery targets, a missed-run policy,
    /// a run history, and a running one can be stopped.
    @Default(false) bool scheduling,

    /// What happened since the last read that the window says once: a
    /// Stop that settled, a Run Now that failed.
    @Default(<HermesJobNotice>[]) List<HermesJobNotice> notices,

    /// The job a save wrote (`hermes.saveJob`): a new job's id, which the
    /// editor saves to from then on.
    String? savedId,

    /// The jobs could not be read. [jobs] are the rows last answered, with
    /// the run just started or stopped marked; empty, keep the ones shown.
    /// After a change, which was made all the same ([savedId] still names
    /// what it wrote), read them again; a poll's next one does.
    @Default(false) bool listFailed,
  }) = _HermesJobs;

  factory HermesJobs.fromJson(Map<String, dynamic> json) =>
      _$HermesJobsFromJson(json);
}

/// Params for `hermes.saveJob`: a new job when [id] is null.
@freezed
abstract class HermesJobEdit with _$HermesJobEdit {
  const factory HermesJobEdit({
    String? id,
    String? name,
    required String prompt,
    required String schedule,

    /// The delivery targets, comma-separated as Hermes stores them (a
    /// Desktop Gateway's); null leaves an edited job's as they are.
    String? deliver,

    /// `default`, `runOnce` or `skip` (a Desktop Gateway's); null leaves
    /// an edited job's as it is.
    String? catchUp,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesJobEdit;

  factory HermesJobEdit.fromJson(Map<String, dynamic> json) =>
      _$HermesJobEditFromJson(json);
}

/// Params for `hermes.setJobEnabled`.
@freezed
abstract class HermesJobToggle with _$HermesJobToggle {
  const factory HermesJobToggle({
    required String id,
    required bool enabled,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use. Null
    /// from an older window, not checked.
    String? connection,
  }) = _HermesJobToggle;

  factory HermesJobToggle.fromJson(Map<String, dynamic> json) =>
      _$HermesJobToggleFromJson(json);
}

@freezed
abstract class HermesSkillDto with _$HermesSkillDto {
  const factory HermesSkillDto({required String name, String? description}) =
      _HermesSkillDto;

  factory HermesSkillDto.fromJson(Map<String, dynamic> json) =>
      _$HermesSkillDtoFromJson(json);
}

@freezed
abstract class HermesToolsetDto with _$HermesToolsetDto {
  const factory HermesToolsetDto({
    required String name,
    @Default('') String label,
    String? description,
    @Default(true) bool enabled,
    @Default(<String>[]) List<String> tools,
  }) = _HermesToolsetDto;

  factory HermesToolsetDto.fromJson(Map<String, dynamic> json) =>
      _$HermesToolsetDtoFromJson(json);
}

/// One row of a Hermes chat's `/` menu: a gateway command or a skill.
@freezed
abstract class HermesCommandDto with _$HermesCommandDto {
  const factory HermesCommandDto({
    /// Without its `/`.
    required String name,
    String? description,

    /// A skill (the menu's Skills group), not one of Hermes' commands.
    @Default(false) bool skill,

    /// What the window does for it instead of sending it as a message, as
    /// Hermes Desktop does (the core's `HermesSlashAction`, by name: `btw`,
    /// `background`, `newChat`, `stop`, `undo`, `retry`, `steer`, `queue`,
    /// `agents`, `compress`). Null: it is sent, and Hermes runs it.
    String? action,

    /// How the words after it are read: `options` (one of the gateway's
    /// completions), `text` (free text) or `mixed`. Null when Hermes did
    /// not say.
    String? argumentMode,

    /// Other names it answers to, without their `/`.
    @Default(<String>[]) List<String> aliases,
  }) = _HermesCommandDto;

  factory HermesCommandDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCommandDtoFromJson(json);
}

/// Reply to `hermes.catalog`: the agent's skills and toolsets, and the
/// `/` commands a Hermes chat's composer offers.
@freezed
abstract class HermesCatalog with _$HermesCatalog {
  const factory HermesCatalog({
    @Default(<HermesSkillDto>[]) List<HermesSkillDto> skills,
    @Default(<HermesToolsetDto>[]) List<HermesToolsetDto> toolsets,

    /// What `/` lists in a Hermes chat: a Desktop Gateway's commands that
    /// it offers to remote clients and that the window can do, then its
    /// skills (an API server's skills only). Empty when the server offers
    /// none.
    @Default(<HermesCommandDto>[]) List<HermesCommandDto> commands,
  }) = _HermesCatalog;

  factory HermesCatalog.fromJson(Map<String, dynamic> json) =>
      _$HermesCatalogFromJson(json);
}

/// Params for `hermes.completeSlash` and `hermes.completePath`: what is
/// typed, in the chat it is typed in.
@freezed
abstract class HermesCompleteRequest with _$HermesCompleteRequest {
  const factory HermesCompleteRequest({
    /// The open chat; null for a new one.
    String? chatId,

    /// `hermes.completeSlash`: the message so far (`/rollback di`).
    /// `hermes.completePath`: the `@` word at the caret (`@file:src/ma`).
    required String text,
  }) = _HermesCompleteRequest;

  factory HermesCompleteRequest.fromJson(Map<String, dynamic> json) =>
      _$HermesCompleteRequestFromJson(json);
}

/// One completion a Desktop Gateway offers.
@freezed
abstract class HermesCompletionDto with _$HermesCompletionDto {
  const factory HermesCompletionDto({
    /// What replaces the typed word.
    required String text,

    /// What the menu shows.
    required String display,

    /// A short note beside it (`dir`, `attach file`); empty for none.
    @Default('') String meta,
  }) = _HermesCompletionDto;

  factory HermesCompletionDto.fromJson(Map<String, dynamic> json) =>
      _$HermesCompletionDtoFromJson(json);
}

/// Reply to `hermes.completeSlash` and `hermes.completePath`.
@freezed
abstract class HermesCompletions with _$HermesCompletions {
  const factory HermesCompletions({
    @Default(<HermesCompletionDto>[]) List<HermesCompletionDto> items,

    /// `hermes.completeSlash`: where in the text (a UTF-16 offset) an
    /// item's [HermesCompletionDto.text] goes, replacing the rest. Null
    /// replaces the whole command word.
    int? replaceFrom,
  }) = _HermesCompletions;

  factory HermesCompletions.fromJson(Map<String, dynamic> json) =>
      _$HermesCompletionsFromJson(json);
}

/// Reply to `hermes.approvalMode.get` and `hermes.approvalMode.set`: when
/// the agent asks before running something.
@freezed
abstract class HermesApprovalModeDto with _$HermesApprovalModeDto {
  const factory HermesApprovalModeDto({
    /// The gateway lets the mode be read and set from here (a session
    /// authority, and an API server, do not).
    @Default(false) bool available,

    /// `manual`, `smart` or `off`; null while unavailable.
    String? mode,
  }) = _HermesApprovalModeDto;

  factory HermesApprovalModeDto.fromJson(Map<String, dynamic> json) =>
      _$HermesApprovalModeDtoFromJson(json);
}

/// Params for `hermes.approvalMode.set`.
@freezed
abstract class HermesApprovalModeSet with _$HermesApprovalModeSet {
  const factory HermesApprovalModeSet({
    /// `manual`, `smart` or `off`.
    required String mode,

    /// The Hermes connection the request was made under
    /// (`HermesChanged.connection`): refused once another is in use.
    String? connection,
  }) = _HermesApprovalModeSet;

  factory HermesApprovalModeSet.fromJson(Map<String, dynamic> json) =>
      _$HermesApprovalModeSetFromJson(json);
}
