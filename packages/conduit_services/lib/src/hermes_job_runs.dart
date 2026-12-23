import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart'
    hide HermesDeliveryOptions;
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart'
    as delivery
    show HermesDeliveryOptions;
import 'package:conduit_core/features/hermes/utils/hermes_schedule_format.dart'
    hide HermesCadenceKind;
import 'package:conduit_protocol/conduit_protocol.dart';

import 'hermes_admin_service.dart' show hermesCadenceDto;

/// What the changes made on one Hermes gateway told of its jobs' runs, kept
/// until a list that was read says otherwise: a read that failed or was
/// refused changes nothing here.
final class HermesJobRuns {
  /// Jobs with a Stop sent, to the run each targets: null until Hermes
  /// answers the Stop, empty when it named no run.
  final Map<String, String?> stopping = <String, String?>{};

  /// Jobs with a Stop whose answer a switch of connection lost, to the run
  /// it was for: Hermes may have it or not, so only a list can tell.
  final Map<String, String> unanswered = <String, String>{};

  /// Jobs whose Run Now Hermes has not answered yet (it answers when the
  /// run ends).
  final Set<String> pending = <String>{};

  /// What the next list says once.
  final List<HermesJobNotice> _notices = <HermesJobNotice>[];

  /// The jobs last read, to draw when a read fails. Nothing is decided by
  /// them: a window says which run its row showed.
  List<HermesJob> rows = const <HermesJob>[];

  /// Whether nothing here waits for this gateway to be in use again.
  bool get isSettled =>
      stopping.isEmpty &&
      unanswered.isEmpty &&
      pending.isEmpty &&
      _notices.isEmpty;

  void say(String jobId, String kind) =>
      _notices.add(HermesJobNotice(jobId: jobId, kind: kind));

  List<HermesJobNotice> takeNotices() {
    final notices = List<HermesJobNotice>.of(_notices);
    _notices.clear();
    return notices;
  }

  /// Settles each Stop by the run it targeted, never by "some run is
  /// live", as the phone's page does. [jobs] is a list just read: one from
  /// before the run would read as its end.
  void settle(List<HermesJob> jobs) {
    for (final MapEntry(key: id, value: execution) in Map<String, String?>.of(
      stopping,
    ).entries) {
      if (execution == null) continue;
      final outcome = hermesJobStopOutcome(_find(jobs, id), execution);
      if (outcome == HermesJobStopOutcome.pending) continue;
      stopping.remove(id);
      say(
        id,
        outcome == HermesJobStopOutcome.cancelled
            ? 'stopped'
            : 'finishedBeforeStop',
      );
    }
    unanswered.removeWhere((id, run) {
      final job = _find(jobs, id);
      final shown = [
        job?.liveExecution,
        job?.latestExecution,
      ].nonNulls.where((execution) => execution.id == run).firstOrNull;
      if (shown?.inFlight ?? false) return false;
      if (shown?.status == 'cancelled') say(id, 'stopped');
      return true;
    });
  }

  /// [job] as the window draws it, with what is known of its run.
  HermesJobDto dto(HermesJob job, delivery.HermesDeliveryOptions? options) {
    final running = job.runInFlight || pending.contains(job.id);
    return HermesJobDto(
      id: job.id,
      name: job.name,
      prompt: job.prompt,
      schedule: job.schedule,
      scheduleText: describeHermesCronSchedule(job.schedule),
      cadence: hermesCadenceDto(parseHermesCronSchedule(job.schedule)),
      enabled: job.enabled,
      lastStatus: job.lastStatus,
      lastError: job.lastError,
      lastRunAtMs: job.lastRun?.millisecondsSinceEpoch,
      nextRunAtMs: job.nextRun?.millisecondsSinceEpoch,
      state: job.state,
      // Routes the core could not read are not shown as `local`: an edit
      // of what is shown would replace them.
      deliver: <HermesDeliveryTargetDto>[
        // A phone's Notify Me (`conduit`) is its own switch, not a target
        // this Mac lists or edits; a save keeps it as it was.
        if (job.deliveryKnown)
          for (final target in parseHermesDeliveryTargets(job.deliveryTarget))
            if (target != kConduitHermesPluginName)
              hermesDeliveryTargetDto(
                options?.optionFor(target) ??
                    describeHermesDeliveryTarget(target),
              ),
      ],
      deliveryKnown: job.deliveryKnown,
      lastDeliveryError: job.lastDeliveryError,
      catchUp: _catchUpName(job.catchUpChoice),
      running: running,
      runId: job.liveRunId,
      stopping: stopping.containsKey(job.id),
      lastCancelReason: running ? null : job.lastCancelReason,
    );
  }

  static String _catchUpName(HermesJobCatchUp value) => switch (value) {
    HermesJobCatchUp.hermesDefault => 'default',
    HermesJobCatchUp.runOnce => 'runOnce',
    HermesJobCatchUp.skip => 'skip',
  };

  static HermesJob? _find(List<HermesJob> jobs, String id) =>
      jobs.where((job) => job.id == id).firstOrNull;
}

HermesDeliveryTargetDto hermesDeliveryTargetDto(HermesDeliveryOption option) =>
    HermesDeliveryTargetDto(
      target: option.target,
      kind: option.kind.name,
      name: option.name,
      available: option.available,
    );
