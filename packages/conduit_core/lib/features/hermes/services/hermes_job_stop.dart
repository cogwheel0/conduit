import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';

/// How long a Stop waits for the list that says which run is live.
const Duration kHermesStopListWait = Duration(seconds: 5);

/// Stops job [id]'s run on [service], unless another run than [shownRun],
/// the one its page showed, is known to be live: Hermes's cancel takes only
/// the job and stops whichever run that is.
///
/// Only a list just read can hold the Stop back. One that cannot be read in
/// [kHermesStopListWait], or no [shownRun] to compare (a Run Now still out,
/// a run known only from its Run Now), sends it all the same: a Stop that
/// does nothing while the agent works is worse than one that reaches a run
/// just started.
Future<HermesJobStopResult> stopShownHermesJobRun(
  HermesDesktopApiService service,
  String id, {
  required String? shownRun,
}) async {
  if (shownRun != null) {
    String? live;
    try {
      final rows = await service
          .listJobs(live: true)
          .timeout(kHermesStopListWait);
      live = rows
          .map(HermesJob.fromJson)
          .nonNulls
          .where((job) => job.id == id)
          .firstOrNull
          ?.liveRunId;
    } catch (_) {
      // Not known: sent.
    }
    if (live != null && live != shownRun) {
      return const HermesJobStopResult(cancelled: false, anotherRunLive: true);
    }
  }
  return service.stopJobRun(id);
}
