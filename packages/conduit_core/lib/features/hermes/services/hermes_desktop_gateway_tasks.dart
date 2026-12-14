part of 'hermes_desktop_api_service.dart';

/// The gateway's background tasks, read and changed by the rules in
/// `hermes_gateway_tasks.dart`: which tasks there are from
/// `/api/model/auxiliary`, what each uses from the config as written.
extension HermesDesktopGatewayTasks on HermesDesktopApiService {
  /// The background tasks. Throws when they could not be read; the merged
  /// read is never a stand-in for the config as written.
  Future<HermesGatewayTasks> gatewayTasks() async =>
      (await _gatewayTasksRead()).shown;

  /// Makes [task] use [target], if it still uses [seen] (what was shown
  /// when it was picked). Sent once: when the gateway asks for a
  /// confirmation first, nothing is written and the outcome is
  /// [HermesGatewayModelOutcome.confirm]; sent again with [confirmed], a
  /// second hold is a refusal. The outcome comes from a read made after
  /// it, and it never throws.
  ///
  /// [stillCurrent] is asked right before the request leaves: false
  /// withdraws it, unsent.
  Future<HermesGatewayTasksChange> changeGatewayTask(
    String task,
    HermesTaskRoute target, {
    required HermesTaskRoute seen,
    bool confirmed = false,
    bool Function()? stillCurrent,
  }) async {
    if (!hermesTaskChangeAllowed(task, target, seen)) {
      return const HermesGatewayTasksChange(
        HermesGatewayModelOutcome.refused,
        reason: HermesGatewayModelReason.failed,
      );
    }
    return _changeTasks(
      body: hermesTaskChangeBody(task, target, seen, confirmed: confirmed),
      confirmed: confirmed,
      stillShown: (before) {
        final listed = before.tasks.where((t) => t.key == task);
        return listed.isNotEmpty && listed.first.route == seen;
      },
      tasks: [task],
      // Compared with what is sent, not what was asked (outer spaces).
      expected: (_) => hermesTaskRouteSent(target),
      stillCurrent: stillCurrent,
    );
  }

  /// Makes every task use the main model, if the tasks are still the ones
  /// shown ([seen]). Sent once, with an empty model, so the gateway can't
  /// hold it for a confirmation; the outcome comes from a read made after
  /// it, and it never throws.
  Future<HermesGatewayTasksChange> useMainModelForAllTasks({
    required List<({String task, HermesTaskRoute route})> seen,
    bool Function()? stillCurrent,
  }) => _changeTasks(
    body: kHermesResetTasksBody,
    confirmed: true,
    stillShown: (before) => hermesTasksStillShown(seen, before),
    tasks: [for (final shown in seen) shown.task],
    expected: hermesMainTaskRoute,
    stillCurrent: stillCurrent,
  );

  Future<HermesGatewayTasksChange> _changeTasks({
    required Map<String, Object?> body,
    required bool confirmed,
    required bool Function(HermesGatewayTasks before) stillShown,
    required List<String> tasks,
    required HermesTaskRoute Function(String task) expected,
    bool Function()? stillCurrent,
  }) async {
    final ({Map<String, Object?> asWritten, HermesGatewayTasks shown}) before;
    try {
      before = await _gatewayTasksRead();
    } catch (error) {
      _logTasksFailure('hermes tasks read before a change failed', error);
      return const HermesGatewayTasksChange(
        HermesGatewayModelOutcome.refused,
        reason: HermesGatewayModelReason.failed,
      );
    }
    HermesGatewayTasksChange refused(HermesGatewayModelReason reason) =>
        HermesGatewayTasksChange(
          HermesGatewayModelOutcome.refused,
          reason: reason,
          current: before.shown,
        );
    if (!stillShown(before.shown)) {
      return refused(HermesGatewayModelReason.changedElsewhere);
    }
    final Object? reply;
    try {
      reply = await _requestJson(
        'POST',
        '/api/model/set',
        body: body,
        resend: false,
        readErrorDetail: true,
        dashboardBeforeSend: stillCurrent,
        beforeNativeSend: stillCurrent,
      );
    } on HermesGatewaySignInRequired {
      return refused(HermesGatewayModelReason.failed);
    } on HermesDashboardRequestWithdrawn {
      return refused(HermesGatewayModelReason.failed);
    } on HermesDashboardSignInExpired catch (error) {
      return refused(
        error.status == 403 &&
                HermesDesktopGatewayModel._isLockRefusal(error.detail)
            ? HermesGatewayModelReason.locked
            : HermesGatewayModelReason.failed,
      );
    } catch (error) {
      final status = HermesDesktopGatewayModel._modelRequestStatus(error);
      DebugLogger.warning(
        'hermes task change failed',
        scope: 'hermes/settings',
        data: {'status': status},
      );
      switch (status) {
        // Each refused before anything was written; their words (a
        // revision, the pick's reason, a config path) are not kept.
        case 503:
          return refused(HermesGatewayModelReason.restartRequired);
        case 400:
          return refused(HermesGatewayModelReason.rejected);
        case 403
            when HermesDesktopGatewayModel._isLockRefusal(
              HermesDesktopGatewayModel._modelRequestDetail(error),
            ):
          return refused(HermesGatewayModelReason.locked);
        case final int status when status >= 400 && status < 500:
          return refused(HermesGatewayModelReason.failed);
      }
      return _afterTasksChange(
        HermesGatewayModelSend.unknown,
        tasks: tasks,
        expected: expected,
        before: before.asWritten[kHermesTasksKey],
      );
    }
    if (reply is Map && reply['confirm_required'] == true) {
      if (confirmed) return refused(HermesGatewayModelReason.rejected);
      return HermesGatewayTasksChange(
        HermesGatewayModelOutcome.confirm,
        current: before.shown,
        warning: cleanHermesGatewayText(reply['confirm_message']),
      );
    }
    return _afterTasksChange(
      reply is Map && reply['ok'] == true
          ? HermesGatewayModelSend.answered
          : HermesGatewayModelSend.unknown,
      tasks: tasks,
      expected: expected,
      before: before.asWritten[kHermesTasksKey],
    );
  }

  Future<HermesGatewayTasksChange> _afterTasksChange(
    HermesGatewayModelSend send, {
    required List<String> tasks,
    required HermesTaskRoute Function(String task) expected,
    required Object? before,
  }) async {
    ({Map<String, Object?> asWritten, HermesGatewayTasks shown})? after;
    try {
      after = await _gatewayTasksRead();
    } catch (error) {
      _logTasksFailure('hermes tasks read after a change failed', error);
    }
    return hermesGatewayTasksOutcome(
      send: send,
      tasks: tasks,
      expected: expected,
      before: before,
      after: after,
    );
  }

  /// The tasks, and the config as written they were read from (which holds
  /// secrets: it never leaves this file).
  Future<({Map<String, Object?> asWritten, HermesGatewayTasks shown})>
  _gatewayTasksRead() async {
    final listed = _requestJson('GET', '/api/model/auxiliary');
    final asWritten = _gatewayConfig(asWritten: true);
    // Each awaited, so a failure of one is never left unhandled while the
    // other is awaited.
    final results = await Future.wait<Object?>([
      listed,
      asWritten,
    ], eagerError: false);
    final config = results[1]! as Map<String, Object?>;
    return (
      asWritten: config,
      shown: readHermesGatewayTasks(results[0], config),
    );
  }

  static void _logTasksFailure(String message, Object error) =>
      DebugLogger.warning(
        message,
        scope: 'hermes/settings',
        data: {
          'status': HermesDesktopGatewayModel._modelRequestStatus(error),
          'error': error.runtimeType.toString(),
        },
      );
}
