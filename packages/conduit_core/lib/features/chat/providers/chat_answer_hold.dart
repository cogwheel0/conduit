part of 'chat_providers.dart';

/// The place of a Hermes turn among the app's running generations, by its owner.
final _generationOf = Expando<ChatGenerationHold>();

/// Where [answerHoldProvider] asks to go on in the background; a test has its own.
final answerHoldHostProvider = Provider<BackgroundExecutionPort>(
  (ref) => BackgroundExecutionPort.hostDefault,
);

/// How long the host is still held once no answer is written here: its
/// notification goes out then, and an iPhone sleeps as soon as it is let go of.
const Duration kAnswerHoldTail = Duration(seconds: 3);

/// How long it is held for answers that only wait for the person: until the alert
/// about that is out.
final Duration kAnswerHoldWait = kWaitingAlertGrace + kAnswerHoldTail;

/// Keeps the app running in the background while an answer is written on this
/// device ([holdLocalChatGeneration]): Direct's, Hermes's, LibreChat's, and what
/// the outbox sends. One hold for all of them, until the last ends. Not for an
/// answer whose server can't be reached, nor for one that waits for the person,
/// both of which can take hours. Open WebUI's streams have holds of their own.
///
/// The platform can end it before that; it is asked for again as the app is
/// in front, for the next time it is left.
final answerHoldProvider = Provider<void>((ref) {
  final host = ref.watch(answerHoldHostProvider);
  const ids = [BackgroundExecutionPort.answersHere];
  var queue = Future<void>.value();
  var held = false;
  // The end that is on its way, when it is due, and whether it is a wait's.
  Timer? end;
  DateTime? due;
  var forWait = false;
  // When the alert about the wait that began last is out. It stays while the
  // server can't be reached meanwhile: the alert goes by when the wait began.
  DateTime? alertOut;

  void tell(Future<void> Function(List<String> ids) change) {
    queue = queue.then((_) async {
      try {
        await change(ids);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'answer-hold-failed',
          scope: 'chat/background',
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
  }

  void callOff() {
    end?.cancel();
    end = null;
    due = null;
  }

  void letGo() {
    callOff();
    if (!held) return;
    held = false;
    tell(host.end);
  }

  void look(_Generations now) {
    if (now.reachable > now.waiting) {
      callOff();
      alertOut = null;
      if (held) return;
      held = true;
      tell(host.begin);
      return;
    }
    final waits = now.waiting > 0;
    final at = clock.now();
    if (!held) {
      // Let go of while its server was gone, and its alert is still to come.
      if (!waits || alertOut?.isAfter(at) != true) return;
      held = true;
      tell(host.begin);
    }
    if (end != null && waits == forWait) return;
    final until = waits
        ? alertOut ??= at.add(kAnswerHoldWait)
        : at.add(kAnswerHoldTail);
    // A wait that is back does not cut a tail short.
    if (waits && due != null && !until.isAfter(due!)) return;
    end?.cancel();
    forWait = waits;
    due = until;
    end = Timer(until.difference(at), letGo);
  }

  // Not `ref.listen`: that sleeps with whoever holds this provider
  // (docs/internals/long-lived-providers.md).
  final generations = ref.container.listen(
    _localChatGenerationsProvider,
    (_, now) => look(now),
    fireImmediately: true,
  );
  final phases = ref.read(appLifecycleProvider).changes.listen((phase) {
    if (held && phase == AppLifecyclePhase.resumed) tell(host.begin);
  });
  ref.onDispose(() {
    generations.close();
    unawaited(phases.cancel());
    letGo();
  });
});

/// The waits of [owner]'s turn while Hermes can't be reached. The answer holds
/// neither the screen nor the app meanwhile.
HermesReachWait _hermesReachWait(dynamic ref, _HermesConversationOwner owner) =>
    HermesReachWait(
      lifecycle: ref.read(appLifecycleProvider) as AppLifecyclePort,
      tell: (reached) => _generationOf[owner]?.reached = reached,
    );

/// Reads a Responses answer whose stream was lost; none for a gateway's.
HermesResponseRecoverer? _hermesRecoverer(
  dynamic ref,
  Object service,
  _HermesConversationOwner owner,
) => service is HermesApiService
    ? hermesResponseRecoverer(service, _hermesReachWait(ref, owner))
    : null;
