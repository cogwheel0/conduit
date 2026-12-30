import 'package:meta/meta.dart';

import 'package:conduit_core/features/automations/models/automation.dart';

/// How "Run now" learns how its run went.
///
/// The server's run route only accepts the request: the run happens in the
/// background and is recorded in the task's history when it finishes. So a
/// host notes what the history held before asking, then reads the newest
/// page every [automationRunPollInterval] until an entry it did not know
/// appears, giving up after [automationRunPollLimit] reads.

/// How often a host reads the history while a requested run is pending.
const Duration automationRunPollInterval = Duration(seconds: 5);

/// How many reads a host makes before it says the run is taking a while.
const int automationRunPollLimit = 24;

/// What the history held when a run was requested.
@immutable
final class AutomationRunBaseline {
  const AutomationRunBaseline({required this.knownIds, this.newestBefore});

  /// Builds the baseline from every run the host has seen: the history it
  /// just read, what it was showing, the task's last run and the run an
  /// earlier request found. The newest time among them, or the task's own
  /// `last_run_at` when that is later, is the floor a new entry must reach.
  factory AutomationRunBaseline.of({
    Iterable<AutomationRun> runs = const <AutomationRun>[],
    Automation? task,
  }) {
    final seen = <AutomationRun>[...runs, ?task?.lastRun];
    int? newest = task?.lastRunAtNs;
    for (final run in seen) {
      final at = run.createdAtNs;
      if (at != null && (newest == null || at > newest)) newest = at;
    }
    return AutomationRunBaseline(
      knownIds: Set<String>.unmodifiable({for (final run in seen) run.id}),
      newestBefore: newest,
    );
  }

  /// Ids already in the history before the request.
  final Set<String> knownIds;

  /// The newest run time seen before the request, or null when there was
  /// none.
  final int? newestBefore;

  /// The run the request produced, from a page of history newest first, or
  /// null when it has not been recorded yet. An entry counts when it is new
  /// and not older than [newestBefore]: a run recorded before the request
  /// but missed by the baseline is not this one.
  AutomationRun? requestedRun(Iterable<AutomationRun> page) {
    for (final run in page) {
      if (knownIds.contains(run.id)) continue;
      final at = run.createdAtNs;
      if (newestBefore == null || (at != null && at >= newestBefore!)) {
        return run;
      }
    }
    return null;
  }
}

/// [page] merged in front of [shown], each run once, newest page first, as
/// a host's history list adopts a fresh read while it polls.
List<AutomationRun> mergeAutomationRuns(
  Iterable<AutomationRun> page,
  Iterable<AutomationRun> shown,
) {
  final known = <String>{};
  return [
    for (final run in page)
      if (known.add(run.id)) run,
    for (final run in shown)
      if (known.add(run.id)) run,
  ];
}

/// Where a Run Now the user asked for on a task's page stands.
enum ScheduledTaskRunPhase {
  idle,

  /// The run request is on its way to the server.
  requesting,

  /// The server accepted the request; history is read until the run shows.
  waiting,
  finished,
  failed,

  /// The run did not show in history in time. It may still finish.
  timedOut,
}

/// The switch can be pressed again while a press of it is out ([pendingActive]); a
/// run waits for that. A manual run is available even on a paused task. Once the request
/// returns, polling history can overlap a pause or resume, but not another run.
final class AutomationActions {
  const AutomationActions({
    required this.active,
    this.available = true,
    this.deleting = false,
    this.pendingActive,
    this.phase = ScheduledTaskRunPhase.idle,
  });

  final bool active;
  final bool available;
  final bool deleting;
  final bool? pendingActive;
  final ScheduledTaskRunPhase phase;

  bool get runBusy =>
      phase == ScheduledTaskRunPhase.requesting ||
      phase == ScheduledTaskRunPhase.waiting;
  bool get canToggle =>
      available &&
      !deleting &&
      phase != ScheduledTaskRunPhase.requesting;
  bool get _shown => pendingActive ?? active;
  bool get canPause => canToggle && _shown;
  bool get canResume => canToggle && !_shown;
  bool get canRun => canToggle && pendingActive == null && !runBusy;
}

/// The newest run the page knows of, and when it ran: the task's own last
/// run, unless Run Now or history has shown a newer one since the task was
/// read, so the Last Run row agrees with history and the run notice.
({AutomationRun? run, int? at}) latestAutomationRun(
  Automation task, {
  AutomationRun? requested,
  Iterable<AutomationRun> history = const [],
}) {
  var run = task.lastRun;
  var at = run?.createdAtNs ?? task.lastRunAtNs;
  if (requested != null && requested.id != run?.id) {
    final requestedAt = requested.createdAtNs;
    if (requestedAt == null || at == null || requestedAt >= at) {
      run = requested;
      at = requestedAt;
    }
  }
  for (final candidate in history) {
    final candidateAt = candidate.createdAtNs;
    if (candidateAt == null) continue;
    // An untimed run cannot be ordered, so a timed one replaces it only when
    // there was none.
    if (at == null ? run == null : candidateAt > at) {
      run = candidate;
      at = candidateAt;
    }
  }
  return (run: run, at: at);
}
