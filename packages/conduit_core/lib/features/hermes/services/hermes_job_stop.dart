import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';

/// How long a Stop waits for the list that says which run is live.
const Duration kHermesStopListWait = Duration(seconds: 5);

/// Stops [run] of job [id], the run the pressed row showed, on [service].
/// Hermes's cancel takes only the job and stops whichever run is live, so a
/// list is read first, and one that shows [run] is not live holds the Stop
/// back.
///
/// Only a list just read can. One that cannot be read in
/// [kHermesStopListWait] or says nothing of the job's runs, or no [run] to
/// compare (a Run Now no list has shown yet), sends it all the same: a Stop
/// that does nothing while the agent works is worse than one that reaches a
/// run just started.
Future<HermesJobStopResult> stopShownHermesJobRun(
  HermesDesktopApiService service,
  String id, {
  required String? run,
}) async {
  if (run != null) {
    try {
      final rows = await service
          .listJobs(live: true)
          .timeout(kHermesStopListWait);
      final jobs = rows.map(HermesJob.fromJson).nonNulls.toList();
      final job = jobs.where((job) => job.id == id).firstOrNull;
      // Hermes lists a job without any run when its run ledger fails it.
      final told = job?.latestExecution != null || job?.liveExecution != null;
      if (told && job?.liveRunId != run) {
        return HermesJobStopResult(cancelled: false, jobsNow: jobs);
      }
    } catch (_) {
      // Not known: sent.
    }
  }
  return service.stopJobRun(id);
}
