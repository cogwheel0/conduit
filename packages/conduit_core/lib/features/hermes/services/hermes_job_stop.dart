import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show hermesConnectionIdentity;
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesBackendService;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';

/// How long a Stop waits for the list that says which run is live.
const Duration kHermesStopListWait = Duration(seconds: 5);

/// Stops [run] of job [id], the run the pressed row showed, on [service].
/// Hermes's cancel takes only the job and stops whichever run is live, so
/// the list is read first ([readJobs]), and one that shows [run] is not live
/// holds the Stop back.
///
/// Only a list just read can. One that cannot be read in
/// [kHermesStopListWait] or says nothing of the job's runs, or no [run] to
/// compare (a Run Now no list has shown yet), sends it all the same: a Stop
/// that does nothing while the agent works is worse than one that reaches a
/// run just started.
///
/// Not so [again], for a run a Stop was already taken for: Hermes may have
/// ended it and started the next since. That one is sent only when a list just
/// read shows [run] still live; [HermesJobStopUncheckedException] says that
/// none could be read.
Future<HermesJobStopResult> stopShownHermesJobRun(
  HermesDesktopApiService service,
  String id, {
  required String? run,
  required Future<List<HermesJob>?> Function() readJobs,
  bool again = false,
}) async {
  List<HermesJob>? jobs;
  if (run != null) {
    try {
      jobs = await readJobs().timeout(kHermesStopListWait);
    } catch (_) {
      // Not known.
    }
  }
  final job = jobs?.where((job) => job.id == id).firstOrNull;
  // Hermes lists a job without any run when its run ledger fails it.
  final told = job?.latestExecution != null || job?.liveExecution != null;
  if (again && (run == null || jobs == null || (job != null && !told))) {
    throw const HermesJobStopUncheckedException();
  }
  if ((again || told) && run != null && job?.liveRunId != run) {
    // The Stop taken before did it: that is what the next list says too.
    return again &&
            hermesJobStopOutcome(job, run) == HermesJobStopOutcome.cancelled
        ? HermesJobStopResult(cancelled: true, executionId: run)
        : const HermesJobStopResult(cancelled: false, endedBefore: true);
  }
  return service.stopJobRun(id);
}

/// A second Stop for a run was not sent: no list could be read that shows the
/// run is still the live one.
final class HermesJobStopUncheckedException implements Exception {
  const HermesJobStopUncheckedException();
}

/// The Stops Hermes took, so that pressing Stop again for the same run cannot
/// reach the one after it.
final class HermesJobStops {
  /// Each job's last one, to the run it was for (null when neither the page
  /// nor Hermes named it).
  final _taken = <(String, String), String?>{};

  /// How often each job was run anew from here.
  final _starts = <(String, String), int>{};

  /// [stopShownHermesJobRun], which knows a second Stop for one run.
  Future<HermesJobStopResult> stop(
    HermesDesktopApiService service,
    String id, {
    required String? run,
    required Future<List<HermesJob>?> Function() readJobs,
  }) async {
    final job = _job(service, id);
    final taken = _taken[job];
    // One taken for a run nobody named may have been for this one.
    final again =
        _taken.containsKey(job) &&
        (run == null || taken == null || run == taken);
    final target = run ?? taken;
    final starts = _starts[job];
    final result = await stopShownHermesJobRun(
      service,
      id,
      run: target,
      readJobs: readJobs,
      again: again,
    );
    // Answered after a Run Now, it says nothing of the run started since.
    if (result.cancelled && _starts[job] == starts) {
      _taken[job] = result.executionId ?? target;
    }
    return result;
  }

  /// Job [id] is run anew: a Stop pressed before a list names that run is its
  /// first.
  void started(HermesBackendService service, String id) {
    final job = _job(service, id);
    _taken.remove(job);
    _starts.update(job, (count) => count + 1, ifAbsent: () => 1);
  }

  /// Job [id] of [service]'s gateway: another one's may have the same id.
  static (String, String) _job(HermesBackendService service, String id) =>
      (hermesConnectionIdentity(service.config), id);
}
