part of 'hermes_run_transport.dart';

/// Reads, best effort, the session Hermes runs [runId] in, and tells
/// [onRunSession] while the run lasts. The read has its own token, ended
/// with the run's: `getRun` cancels the token it is given on a bad answer,
/// and keys its recovery deadline to it, so the run's own token would let a
/// failed read end the reply and start the run's recovery window early.
void _lookUpRunSession(
  HermesApiService service,
  String runId,
  CancelToken runCancelToken,
  void Function(String sessionId) onRunSession,
  List<String> sensitiveValues,
) {
  final lookupCancelToken = CancelToken();
  unawaited(
    runCancelToken.whenCancel.then<void>(
      (_) => _signalHermesTransportCancellation(lookupCancelToken),
    ),
  );
  unawaited(() async {
    try {
      final run = await service.getRun(runId, cancelToken: lookupCancelToken);
      final id = validateHermesOpaqueIdentifier(
        run['session_id'],
        sensitiveValues: sensitiveValues,
      );
      if (id != null && !runCancelToken.isCancelled) onRunSession(id);
    } catch (_) {
      // Best effort: the reply goes on either way.
    }
  }());
}
