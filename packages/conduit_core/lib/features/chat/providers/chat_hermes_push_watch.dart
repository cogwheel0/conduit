part of 'chat_providers.dart';

/// The longest a turn waits for its session's first watch before its run.
const Duration kHermesFirstWatchWait = Duration(seconds: 2);

/// Tells the Hermes push plugin that Conduit started a reply in [sessionId],
/// so it pushes when the reply finishes, on any connection: a session
/// authority runs a desktop-mode chat as a `local` session like Hermes
/// Desktop's own, and only the watch says it is Conduit's. A Hermes turn in
/// an Open WebUI chat is never watched: that chat's server notifies about
/// it, and it is not announced here either. A voice call's turn
/// ([voiceCall]) ends the session's watch instead, once any reply before it
/// has ended: its reply is heard in the call. Every turn of a call sends
/// that, and the next typed turn watches again. A plugin older than 1.2.0
/// can't end a watch, and the call then notifies as before; so does a
/// `mobile` session (a dashboard without a session authority), which needs
/// none.
///
/// With a [cancelToken] (a turn about to start its run) it also waits, at
/// most [kHermesFirstWatchWait], for push to say the plugin took the watch
/// when that is worth it (a session's first watch, see
/// `PushCoordinator.watchHermesSession`), or for a call's unwatch: the
/// plugin decides a reply or a prompt against the watches it holds when it
/// happens. A Stop ends the wait at once; a failed request ends it too. It
/// never throws.
Future<void> _watchHermesSessionForPush(
  dynamic ref,
  HermesBackendService service,
  String sessionId, {
  required bool usesOpenWebUiBackend,
  required bool voiceCall,
  CancelToken? cancelToken,
}) async {
  if (usesOpenWebUiBackend) return;
  final connectionId = service.config.connectionId;
  if (connectionId == null || connectionId.isEmpty) return;
  final HermesPushWatches watches = ref.read(hermesPushWatchesProvider);
  // A legacy dashboard's wire, which decides whether to wait, as its socket
  // says now: nothing may have asked it yet.
  watches.sessionAuthority(
    connectionId,
    live: hermesDashboardSessionAuthority(service, connectionId),
  );
  if (voiceCall) {
    await _waitForHermesPush(() {
      final unwatch = ref.read(pushHermesSessionUnwatchProvider);
      return unwatch is PushHermesSessionUnwatch
          ? unwatch(connectionId, sessionId)
          : null;
    }, cancelToken);
    return;
  }
  await _waitForHermesPush(() {
    final watch = ref.read(pushHermesSessionWatchProvider);
    return watch is PushHermesSessionWatch
        ? watch(connectionId, sessionId)
        : null;
  }, cancelToken);
}

/// For a [voiceCall] turn starting now, whether the call that sent it is
/// still live as its reply finishes: the reply is then heard, the app adds
/// no alert of its own, and the call's unwatch leaves no push. A reply that
/// outlives its call (even with a newer call live by then), or a typed
/// turn's, is an ordinary answer, announced as one. A call is told apart by
/// when it started.
bool Function() _voiceCallStillLive(dynamic ref, bool voiceCall) {
  final startedAt = voiceCall ? _liveVoiceCallStart(ref) : null;
  return () => startedAt != null && _liveVoiceCallStart(ref) == startedAt;
}

/// When the call live in this host started, or null with none. A host with
/// no call controller has no call live, and none is made here.
DateTime? _liveVoiceCallStart(dynamic ref) {
  if (ref.exists(chatVoiceModeControllerProvider) != true) return null;
  final ChatVoiceModeSnapshot call = ref.read(chatVoiceModeControllerProvider);
  return call.isActive ? call.startedAt : null;
}

/// Notes that a Hermes turn in [sessionId] sends its run now, after every
/// other check: its reply counts as pushed only on the watch and plugin
/// version known at this point (`HermesPushWatches.startTurn`), so a watch
/// acknowledged later counts from the next turn.
void _noteHermesRunStart(
  dynamic ref,
  HermesBackendService service,
  String? sessionId, {
  required bool usesOpenWebUiBackend,
}) {
  final connectionId = service.config.connectionId;
  if (usesOpenWebUiBackend ||
      connectionId == null ||
      connectionId.isEmpty ||
      sessionId == null ||
      sessionId.isEmpty) {
    return;
  }
  final HermesPushWatches watches = ref.read(hermesPushWatchesProvider);
  final PushState? push = ref.read(pushStateIfUsedProvider);
  watches.startTurn(
    connectionId,
    sessionId,
    waitingPushed:
        push?.targets[PushTarget.hermesScope(connectionId)]?.events.contains(
          'waiting',
        ) ??
        false,
  );
}

/// Notes for push that Hermes answered a turn as one of [sessionId]: the
/// session it [created] for a new chain, which is watched from here, or
/// another than the one [requested]. The session list tells a compressed
/// chat, whose first session Hermes answers with, from a chain it moved to a
/// new session; not listed, it counts as new, and the app keeps its alert.
void _noteHermesSessionEstablished(
  dynamic ref,
  HermesBackendService service,
  String sessionId, {
  required String? requested,
  required bool created,
  required bool usesOpenWebUiBackend,
  required bool voiceCall,
}) {
  if (created) {
    // Its session comes from the run itself: nothing to wait for, and a
    // call's has no watch to end.
    if (!voiceCall) {
      unawaited(
        _watchHermesSessionForPush(
          ref,
          service,
          sessionId,
          usesOpenWebUiBackend: usesOpenWebUiBackend,
          voiceCall: false,
        ),
      );
    }
    _noteHermesRunStart(
      ref,
      service,
      sessionId,
      usesOpenWebUiBackend: usesOpenWebUiBackend,
    );
    return;
  }
  final connectionId = service.config.connectionId;
  if (usesOpenWebUiBackend ||
      connectionId == null ||
      requested == null ||
      requested == sessionId) {
    return;
  }
  final List<HermesSessionSummary> listed =
      ref.exists(hermesSessionsProvider) == true
      ? ref.read(hermesSessionsProvider).value ?? const []
      : const [];
  final HermesPushWatches watches = ref.read(hermesPushWatchesProvider);
  watches.continueTurn(
    connectionId,
    from: requested,
    to: sessionId,
    sameChat: listed.any(
      (session) =>
          session.id == requested && session.lineageRootId == sessionId,
    ),
  );
}

/// Sends a watch or an unwatch ([send]) and, for a turn about to start its
/// run ([cancelToken]), waits at most [kHermesFirstWatchWait] for its answer
/// when [send] answers a future.
Future<void> _waitForHermesPush(
  Object? Function() send,
  CancelToken? cancelToken,
) async {
  final Object? acknowledged;
  try {
    acknowledged = send();
  } catch (_) {
    return; // Push is best effort.
  }
  if (acknowledged is! Future<void> || cancelToken == null) return;
  final waited = Completer<void>();
  void done([Object? _]) {
    if (!waited.isCompleted) waited.complete();
  }

  final cap = Timer(kHermesFirstWatchWait, done);
  unawaited(acknowledged.then(done, onError: done));
  unawaited(cancelToken.whenCancel.then(done));
  await waited.future;
  cap.cancel();
}
