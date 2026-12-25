part of 'chat_providers.dart';

Future<void> _deleteLateHermesSessionWithinDeadline(
  HermesBackendService service,
  String sessionId, {
  required Duration deadline,
}) async {
  if (deadline <= Duration.zero) {
    throw ArgumentError.value(deadline, 'deadline');
  }

  // The run token is already cancelled in this branch. Cleanup needs an
  // independent token so Dio can send the best-effort DELETE, while the outer
  // timeout remains an absolute bound even if the peer keeps trickling bytes.
  final cleanupCancelToken = CancelToken();
  await service
      .deleteSession(sessionId, cancelToken: cleanupCancelToken)
      .timeout(
        deadline,
        onTimeout: () {
          if (!cleanupCancelToken.isCancelled) {
            cleanupCancelToken.cancel('late-session-cleanup-timeout');
          }
          throw TimeoutException(
            'Hermes late-session cleanup exceeded its deadline.',
          );
        },
      );
}

void _deleteLateHermesSessionBestEffort(
  HermesBackendService service,
  String sessionId, {
  required Duration deadline,
}) {
  unawaited(
    _deleteLateHermesSessionWithinDeadline(
      service,
      sessionId,
      deadline: deadline,
    ).then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        // Provider errors and stacks may reflect credentials or opaque ids.
        // This cleanup is detached from run/database ownership by design.
        DebugLogger.error(
          'late-session-cleanup-failed',
          scope: 'hermes/transport',
        );
      },
    ),
  );
}
