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

  /// Jobs whose Run Now Hermes has not answered yet (it answers when the
  /// run ends).
  final Set<String> pending = <String>{};

  /// What the next list says once.
  final List<HermesJobNotice> _notices = <HermesJobNotice>[];

  /// The jobs a window was last answered with.
  List<HermesJob> shown = const <HermesJob>[];

  /// Whether nothing here waits for this gateway to be in use again.
  bool get isSettled => stopping.isEmpty && pending.isEmpty && _notices.isEmpty;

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
  }

  /// Why a Stop of [id] must not be sent, as a notice's kind, or null to
  /// send it. Hermes stops whichever run of the job is live, so the live run
  /// of [job], read just now, has to be the one the window was shown.
  String? stopRefusal(String id, HermesJob? job) {
    final live = _liveRun(job);
    if (live == null) return 'nothingToStop';
    final asked = _liveRun(_find(shown, id));
    if (asked == null) return 'stopFailed';
    return asked == live ? null : 'finishedBeforeStop';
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

  static String? _liveRun(HermesJob? job) {
    final latest = job?.latestExecution;
    return job?.liveExecution?.id ??
        (latest != null && latest.inFlight ? latest.id : null);
  }
}

HermesDeliveryTargetDto hermesDeliveryTargetDto(HermesDeliveryOption option) =>
    HermesDeliveryTargetDto(
      target: option.target,
      kind: option.kind.name,
      name: option.name,
      available: option.available,
    );
