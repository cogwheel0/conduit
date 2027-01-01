import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_reads.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_job_stop.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/providers/unanswered_deletes.dart';
import 'package:conduit_core/providers/unanswered_switches.dart';
import 'package:riverpod/riverpod.dart';

/// The user's scheduled Hermes jobs (`/api/jobs`).
class HermesJobsController extends AsyncNotifier<List<HermesJob>>
    with HermesListReads<List<HermesJob>> {
  /// Bumped by every rebuild and by each change made here (as it starts and
  /// once it is answered): a quiet refresh read before a change must not
  /// put the list from before it back.
  int _generation = 0;
  final _stops = HermesJobStops();

  /// The jobs being paused or resumed, and those being deleted, on [_switchesOf].
  var _switches = UnansweredSwitches<String>();
  var _deletes = UnansweredDeletes<String>();
  HermesBackendService? _switchesOf;

  @override
  Future<List<HermesJob>> build() async {
    _generation++;
    final service = ref.watch(hermesApiServiceProvider);
    if (!identical(service, _switchesOf)) {
      _switchesOf = service;
      _switches = UnansweredSwitches();
      _deletes = UnansweredDeletes();
    }
    if (service == null) return const [];
    return reading(() async => _shown(await _load(service)));
  }

  List<HermesJob> _shown(List<HermesJob> jobs) => [
    for (final job in jobs)
      if (!_deletes.isOut(job.id))
        job.turned(_switches.shown(job.id, job.enabled)),
  ];

  /// Runs [change], marking the list read before it and while it runs as
  /// stale.
  Future<T> _changing<T>(Future<T> Function() change) async {
    _generation++;
    try {
      return await change();
    } finally {
      _generation++;
    }
  }

  /// A [live] read is the quiet poll of a page watching runs.
  static Future<List<HermesJob>> _load(
    HermesBackendService service, {
    bool live = false,
  }) async {
    final raw = service is HermesDesktopApiService
        ? await service.listJobs(live: live)
        : await service.listJobs();
    return raw.map(HermesJob.fromJson).nonNulls.toList();
  }

  HermesBackendService get _service =>
      ref.read(hermesApiServiceProvider) ??
      (throw StateError('Hermes is not configured'));

  /// The quiet refresh in flight, and the connection it reads: this notifier
  /// outlives a switch, and the next connection must not share it.
  (HermesBackendService, int, Future<List<HermesJob>>)? _refreshing;

  /// Reloads the list in place, without a loading state, to watch a live run.
  /// A failure keeps the list and answers null; each call notes a refusal.
  Future<List<HermesJob>?> refreshQuietly() async {
    final service = ref.read(hermesApiServiceProvider);
    if (service == null) return null;
    try {
      return await _readNewest(service);
    } catch (error) {
      if (tailscaleRefusalIn(error) case final refusal?) witnessed(refusal);
      return null;
    }
  }

  /// The one way a list read beside the one shown replaces it: one that comes
  /// or fails after something newer ([_generation]) is read again. Calls
  /// that overlap share a request. Null once [service] is not in use.
  Future<List<HermesJob>?> _readNewest(HermesBackendService service) async {
    bool inUse() =>
        ref.mounted && identical(ref.read(hermesApiServiceProvider), service);
    while (inUse()) {
      final generation = _generation;
      final pending = switch (_refreshing) {
        (final asked, final at, final jobs)
            when identical(asked, service) && at == generation =>
          jobs,
        _ => _load(service, live: true),
      };
      _refreshing = (service, generation, pending);
      try {
        final read = await pending;
        if (inUse() && generation == _generation) {
          final jobs = _shown(read);
          publish(jobs);
          return jobs;
        }
      } catch (_) {
        if (!inUse() || generation == _generation) rethrow;
      } finally {
        if (identical(_refreshing?.$3, pending)) _refreshing = null;
      }
    }
    return null;
  }

  /// Job [id] as the gateway holds it now: read again for a change that
  /// merges with what the job stores (its delivery), never taken from a list
  /// read before, which another device may have changed since. A read that
  /// fails fails it; a job no longer listed is [HermesJobNotFoundException].
  Future<HermesJob> current(String id) async {
    final jobs = await _load(_service);
    return jobs.where((job) => job.id == id).firstOrNull ??
        (throw const HermesJobNotFoundException());
  }

  /// Creates a job and answers it as the server returned it, or null when
  /// the answer named no job. [deliver] and [catchUp] apply on the Desktop
  /// Gateway; the API server keeps its default (`local`, Hermes' catch-up
  /// policy).
  Future<HermesJob?> create({
    required String name,
    required String prompt,
    required String schedule,
    String? deliver,
    HermesJobCatchUp catchUp = HermesJobCatchUp.hermesDefault,
  }) async {
    final service = _service;
    final created = await _changing(() async {
      if (service is HermesDesktopApiService) {
        return service.createJob(
          name: name,
          prompt: prompt,
          schedule: schedule,
          deliver: deliver ?? kHermesLocalDeliveryTarget,
          catchUp: catchUp,
        );
      }
      return service.createJob(name: name, prompt: prompt, schedule: schedule);
    });
    ref.invalidateSelf();
    // The API server wraps the job as {"job": …}; the dashboard does not.
    final job = created['job'];
    return HermesJob.fromJson(
      job is Map ? Map<String, dynamic>.from(job) : created,
    );
  }

  /// A null [deliver] or [catchUp] leaves the job's value as stored.
  Future<void> edit(
    String id, {
    String? name,
    String? prompt,
    String? schedule,
    String? deliver,
    HermesJobCatchUp? catchUp,
  }) async {
    final service = _service;
    await _changing(() async {
      if (service is HermesDesktopApiService) {
        await service.updateJob(
          id,
          name: name,
          prompt: prompt,
          schedule: schedule,
          deliver: deliver,
          catchUp: catchUp,
        );
      } else {
        await service.updateJob(
          id,
          name: name,
          prompt: prompt,
          schedule: schedule,
        );
      }
    });
    ref.invalidateSelf();
  }

  /// Stops the job's running run. Only the Desktop Gateway can; the API
  /// server has no cancel route. [run]: see [stopShownHermesJobRun].
  Future<HermesJobStopResult> stopRun(String id, {String? run}) async {
    final service = _service;
    if (service is! HermesDesktopApiService) {
      throw const HermesJobStopUnsupportedException();
    }
    // A poll read before the cancel must not settle the Stop.
    final result = await _changing(
      () => _stops.stop(
        service,
        id,
        run: run,
        readJobs: () => _readNewest(service),
      ),
    );
    ref.invalidate(hermesJobRunsProvider(id));
    return result;
  }

  /// Pauses or resumes job [id]: shown at once, and as it was again where that is
  /// refused, which throws. Answers whether nobody turned it once more since.
  Future<bool> setEnabled(String id, bool enabled) async {
    final service = _service;
    final switches = _switches;
    bool still() => ref.mounted && identical(switches, _switches);
    final job = state.value?.where((job) => job.id == id).firstOrNull;
    try {
      return await _changing(
        () => switches.press(
          id,
          enabled,
          said: job?.enabled ?? !enabled,
          send: (on) async {
            await (on ? service.resumeJob(id) : service.pauseJob(id));
            return on;
          },
          shows: (on) {
            final jobs = state.value;
            if (!still() || jobs == null) return;
            publish([
              for (final job in jobs) job.id == id ? job.turned(on) : job,
            ]);
          },
        ),
      );
    } finally {
      // Also refused: an answer that never came leaves it open what Hermes has.
      if (still()) ref.invalidateSelf();
    }
  }

  Future<void> runNow(String id) async {
    _stops.started(_service, id);
    try {
      await _service.runJob(id);
    } on HermesDashboardRequestWithdrawn {
      // A Stop withdrew it before it was sent: the job did not run.
      return;
    }
    ref.invalidate(hermesJobRunsProvider(id));
  }

  /// Deletes job [id]: gone from the list at once, and back in its place where that is
  /// refused, which throws.
  Future<void> delete(String id) async {
    final service = _service;
    final deletes = _deletes;
    bool still() => ref.mounted && identical(deletes, _deletes);
    final before = state.value ?? const <HermesJob>[];
    final at = before.indexWhere((job) => job.id == id);
    try {
      await _changing(
        () => deletes.press(
          id,
          send: () => service.deleteJob(id),
          shows: () {
            final jobs = state.value;
            if (!still() || jobs == null || at < 0) return;
            final others = [
              for (final job in jobs)
                if (job.id != id) job,
            ];
            publish([
              ...others.take(at),
              if (!deletes.isOut(id)) before[at],
              ...others.skip(at),
            ]);
          },
        ),
      );
    } finally {
      // Also refused: an answer that never came leaves it open what Hermes has.
      if (still()) ref.invalidateSelf();
    }
  }
}

final hermesJobsProvider =
    AsyncNotifierProvider<HermesJobsController, List<HermesJob>>(
      HermesJobsController.new,
      retry: doNotRetryHermesListRead,
    );
