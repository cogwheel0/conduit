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

/// What is known of the runs of one Hermes gateway's jobs, for as long as it
/// is the one in use.
final class HermesJobRuns {
  HermesJobRuns(this.gateway);

  /// Its identity: a client built again for it is no other gateway.
  final String gateway;

  /// The jobs last read, and whether they may be changed; null before the
  /// first list.
  List<HermesJob>? rows;
  bool? writable;

  /// Jobs whose Run Now Hermes has not answered yet (it answers when the
  /// run ends); true once that answer was lost, and only a list can tell.
  final Map<String, bool> pending = <String, bool>{};

  /// Jobs with a Stop sent, to the run each targets: null until Hermes
  /// answers the Stop, empty when it named no run.
  final Map<String, String?> stopping = <String, String?>{};

  /// What the next list says once.
  final List<HermesJobNotice> _notices = <HermesJobNotice>[];

  void say(String jobId, String kind) =>
      _notices.add(HermesJobNotice(jobId: jobId, kind: kind));

  List<HermesJobNotice> takeNotices() {
    final notices = List<HermesJobNotice>.of(_notices);
    _notices.clear();
    return notices;
  }

  /// [jobs] were read. Settles each Stop by the run it targeted, never by
  /// "some run is live", as the phone's page does.
  void read(List<HermesJob> jobs) {
    rows = jobs;
    pending.removeWhere((_, lost) => lost);
    stopping.removeWhere((id, execution) {
      if (execution == null) return false;
      final job = jobs.where((job) => job.id == id).firstOrNull;
      final outcome = hermesJobStopOutcome(job, execution);
      if (outcome == HermesJobStopOutcome.pending) return false;
      say(
        id,
        outcome == HermesJobStopOutcome.cancelled
            ? 'stopped'
            : 'finishedBeforeStop',
      );
      return true;
    });
  }

  /// The list could not be read: whether a stopped run goes on is not known,
  /// so Stop is there again for it.
  void unread() => stopping.clear();

  /// [job] as the window draws it, with what is known of its run.
  HermesJobDto dto(HermesJob job, delivery.HermesDeliveryOptions? options) {
    final running = job.runInFlight || pending.containsKey(job.id);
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
}

HermesDeliveryTargetDto hermesDeliveryTargetDto(HermesDeliveryOption option) =>
    HermesDeliveryTargetDto(
      target: option.target,
      kind: option.kind.name,
      name: option.name,
      available: option.available,
    );
