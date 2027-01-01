import 'dart:async';

import 'package:dio/dio.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart'
    show HermesPendingDesktopDecision;

final class HermesResponseStream {
  const HermesResponseStream({
    required this.events,
    this.sessionId,
    this.promptAccepted,
    this.promptUnsure,
    this.transcriptCut,
    this.newestRowBefore,
  });

  final Stream<HermesRunEvent> events;
  final String? sessionId;

  /// Whether Hermes took the turn's prompt into its session; null when the
  /// transport does not say, and then it counts as taken.
  final bool Function()? promptAccepted;

  /// Whether the prompt was sent, with no answer that says whether Hermes has
  /// it; never while it is accepted.
  final bool Function()? promptUnsure;

  /// Whether the session's transcript was cut for the prompt, or may have been: what
  /// comes after the cut is gone there, also where the prompt was refused then.
  final bool Function()? transcriptCut;

  /// The newest row the session held as the turn went out, 0 for none. What it
  /// names is another turn's, also one that this device never read. Null where
  /// Hermes can't say.
  final Future<int?>? newestRowBefore;
}

final class HermesDesktopSessionOptions {
  const HermesDesktopSessionOptions({
    this.model,
    this.provider,
    this.reasoningEffort,
    this.fast,
  });

  final String? model;
  final String? provider;
  final String? reasoningEffort;
  final bool? fast;

  String get fingerprint =>
      '${provider ?? ''}\u0000${model ?? ''}\u0000${reasoningEffort ?? ''}\u0000${fast ?? ''}';
}

/// Shared settings, session, and scheduler surface implemented by both Hermes
/// connection modes. Turn streaming remains transport-specific.
abstract interface class HermesBackendService {
  HermesConfig get config;

  Future<bool> health();
  Future<List<Map<String, dynamic>>> listSkills();
  Future<String> createSession({String? title, CancelToken? cancelToken});
  /// Lists sessions. With [excludeScheduledRuns], asks the server to leave
  /// out the sessions scheduled jobs start (source `cron`) where it can, so
  /// they do not crowd chats out of the page it returns. A server that
  /// cannot still lists them; callers filter as well.
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  });
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  });
  Future<void> renameSession(String id, String title);

  /// Sets a session's sidebar flags; a null flag is left as it is.
  /// [unread] marks it read or unread where the server keeps read state.
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  });

  /// Archived sessions, newest first, or null when the server cannot list
  /// them (the API server lists only sessions that are not archived).
  Future<List<Map<String, dynamic>>?> listArchivedSessions();

  /// One session's row, or null when the server no longer has it.
  Future<Map<String, dynamic>?> getSession(String id);
  Future<void> deleteSession(String id, {CancelToken? cancelToken});
  Future<String> forkSession(String id);
  Future<Map<String, dynamic>> getCapabilities();
  Future<List<Map<String, dynamic>>> listToolsets();
  Future<Map<String, dynamic>> healthDetailed();
  Future<List<Map<String, dynamic>>> listJobs();
  Future<Map<String, dynamic>> createJob({
    required String name,
    required String prompt,
    required String schedule,
  });
  /// [deliver] replaces the job's delivery targets, a comma-separated list
  /// such as `local,conduit`.
  Future<void> updateJob(
    String id, {
    String? name,
    String? prompt,
    String? schedule,
    bool? enabled,
    String? deliver,
  });
  Future<void> deleteJob(String id);
  Future<void> pauseJob(String id);
  Future<void> resumeJob(String id);
  Future<void> runJob(String id);
  Future<void> resolveApproval(
    String runId, {
    required String approvalId,
    required bool approved,
  });
  void close();
}

abstract interface class HermesResponsesTurnService
    implements HermesBackendService {
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? instructions,
    String? reasoningEffort,
    CancelToken? cancelToken,
  });
}

/// Legacy name retained for Responses transport test doubles and callers.
abstract interface class HermesTurnService
    implements HermesResponsesTurnService {}

abstract interface class HermesDesktopTurnService
    implements HermesBackendService {
  /// Session [id]'s transcript as Hermes stores it now. Unlike
  /// [getSessionMessages], a shorter read never gives way to a longer one
  /// read earlier: an edit, undo, or branch must match what is there, even
  /// after another app shortened it.
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(String id);

  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  });

  /// [voiceContext] marks the turn as one a realtime call handed over: the
  /// recent spoken conversation, which the model reads and the session's
  /// transcript does not keep.
  ///
  /// [truncateBeforeRowId] makes the turn an edit or a regenerate: the
  /// session's transcript is cut before that user row first, so every
  /// Hermes surface sees the same history. [truncateSeenThroughRowId] is the
  /// last row the session held when the cut was chosen: a turn stored after
  /// it refuses the cut rather than being cut too.
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  });
}

/// Why a turn is cancelled that the person stops, and not what ends around it, such
/// as its account or its connection.
const String kHermesTurnStopped = 'stopped';

final _unheardStops = Expando<Completer<void>>('hermes-stops-unheard');

/// Completes once it isn't known whether Hermes goes on with the turn that [stop]
/// stopped: it refused that, or didn't say in time that it heard it. Asked for before
/// the turn has begun, as it can be stopped while its prompt is on its way.
Future<void> hermesStopUnheard(CancelToken stop) =>
    (_unheardStops[stop] ??= Completer()).future;

void tellHermesStopUnheard(CancelToken stop) {
  final told = _unheardStops[stop] ??= Completer();
  if (!told.isCompleted) told.complete();
}

/// Why a turn is cancelled that ends here alone, as the app does: Hermes goes on
/// with it, and is told nothing.
const String kHermesTurnLeft = 'Left to Hermes';

/// Whether [turn] was cancelled so, and not stopped.
bool hermesTurnIsLeft(CancelToken? turn) =>
    turn?.cancelError?.error == kHermesTurnLeft;

/// The turns of a gateway's sessions, whoever asked for them.
abstract interface class HermesSessionTurns {
  /// Whether one runs in session [storedId], as last heard.
  HermesDesktopTurnState turnStateFor(String storedId);

  /// Stops the one that runs in session [storedId].
  Future<void> interrupt(String storedId);
}

/// What a gateway's sessions wait for the person on, whoever asked there.
abstract interface class HermesSessionPrompts implements HermesSessionTurns {
  /// What session [storedId] waits on.
  Future<List<HermesPendingDesktopDecision>> pendingDecisionsForSession(
    String storedId,
  );

  /// Tells of a session that has something new to read, what it waits on included.
  Stream<String> get transcriptChanges;
}

/// A Desktop Gateway a new session can be given the chat so far on: one
/// without a session authority, whose create refuses that.
abstract interface class HermesSessionHistoryService
    implements HermesDesktopTurnService {
  /// Whether [createDesktopSession] can send its history, as the gateway is
  /// connected now; false when it can't be told. Another one can answer after
  /// a reconnect: a create with a history is then refused.
  Future<bool> takesSessionHistory();

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    List<Map<String, String>> history,
  });
}

typedef HermesTurnStarter = Future<HermesResponseStream> Function(
  CancelToken cancelToken,
);

/// The chat got a turn from elsewhere since what is asked for was chosen:
/// nothing was changed or sent.
final class HermesChatChanged extends StateError {
  HermesChatChanged() : super('The Hermes chat changed. Try again.');
}

/// A model switch Hermes held for the user's confirmation (a pricier,
/// data-sharing or smaller-context model): the chat is still on its old
/// model, so the message was not sent. [message] says why, for the chat.
final class HermesModelSwitchHeld implements Exception {
  const HermesModelSwitchHeld(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A model switch Hermes holds for the user's confirmation, as the chat asks
/// about it: the target, and Hermes' own reason (the guard's warning).
final class HermesHeldModelSwitch {
  const HermesHeldModelSwitch({
    required this.model,
    this.provider,
    this.reason,
    this.sessionId,
    this.stopped,
  });

  final String model;
  final String? provider;

  /// Hermes' explanation, bounded; null when it gave none.
  final String? reason;

  /// The Hermes session whose send waits on the answer: a host that asks
  /// elsewhere than its chat (another window) shows the question only with
  /// that chat.
  final String? sessionId;

  /// Completes when that send is stopped: the question is withdrawn then,
  /// with no answer.
  final Future<void>? stopped;
}

/// Asks the user whether to switch the chat to a model Hermes holds for
/// confirmation and send the waiting message. Resolves true to switch,
/// false to keep the chat's current model, and null when nobody could be
/// asked: the held switch is then refused, as without a prompt.
typedef HermesModelSwitchPrompt =
    Future<bool?> Function(HermesHeldModelSwitch held);

/// The user kept the chat's current model when Hermes held a switch for
/// their confirmation: nothing was sent. [previousModel] and
/// [previousProvider] are the selection this app last applied to the
/// session, when it applied one, so the chat's picker can return to it.
final class HermesModelSwitchDeclined implements Exception {
  const HermesModelSwitchDeclined({
    required this.model,
    this.previousModel,
    this.previousProvider,
  });

  /// The model the user kept the chat from switching to.
  final String model;
  final String? previousModel;
  final String? previousProvider;

  String get message =>
      'Kept the current model instead of switching to $model. Nothing was '
      'sent; your message is still in the chat.';

  @override
  String toString() => message;
}

/// Hermes rejected a steer without saying whether the running turn already
/// saw it (an acknowledgement that timed out after delivery). It is not
/// sent again, since the agent may have it: the user decides.
final class HermesSteerUncertain implements Exception {
  const HermesSteerUncertain();

  @override
  String toString() => 'Hermes did not confirm the steer.';
}

/// Hermes kept answering that its gateway is not ready (it is starting,
/// restarting or draining), which is not a sign-in problem.
/// Hermes no longer lists the request an answer was for: it was answered on
/// another surface, or it expired. The answer was not sent.
final class HermesDecisionAlreadySettled implements Exception {
  const HermesDecisionAlreadySettled();

  @override
  String toString() => 'Hermes already settled this request.';
}

/// An answer was sent, and the connection ended or stayed silent before Hermes
/// said that it took it.
final class HermesDecisionAnswerUncertain implements Exception {
  const HermesDecisionAnswerUncertain();

  @override
  String toString() => 'Hermes did not confirm the answer.';
}

/// Hermes couldn't be reached to send it an answer: nothing of that went out.
final class HermesDecisionAnswerNotSent implements Exception {
  const HermesDecisionAnswerNotSent();

  @override
  String toString() => 'The answer was not sent: Hermes was not reached.';
}

/// An answer was held back just before it was sent: the chat or card it
/// was given in had gone. Nothing reached Hermes.
final class HermesDecisionAnswerWithdrawn implements Exception {
  const HermesDecisionAnswerWithdrawn();

  @override
  String toString() => 'The answer was withdrawn before it was sent.';
}

final class HermesDesktopGatewayStartingException implements Exception {
  const HermesDesktopGatewayStartingException();

  String get message =>
      'Hermes is starting or restarting. Try again in a moment.';

  @override
  String toString() => message;
}

/// The gateway cannot tell where a session stands, so a turn it may already
/// be running would be sent twice: only updating Hermes helps.
final class HermesGatewayTooOld extends StateError {
  HermesGatewayTooOld()
    : super(
        'This Hermes Desktop Gateway is too old for safe chat recovery. '
        'Upgrade Hermes and try again.',
      );
}

/// The gateway no longer accepts this connection's native sign-in: it has no
/// tokens, or Hermes refused to renew them. Only signing in again helps.
///
/// A [StateError], as a missing sign-in always was, so callers that treat
/// one as "sign in needed" keep doing so.
final class HermesGatewaySignInRequired extends StateError {
  HermesGatewaySignInRequired() : super(_text);

  static const String _text =
      'Hermes signed Conduit out of this gateway. Sign in again to continue.';
}
