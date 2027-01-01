import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/hermes_job_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_page_ids.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../push/push_test_support.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

HermesJob _job({
  String? status,
  String? error,
  String run = 'exec-1',
  String deliver = 'local',
  DateTime? next,
}) => HermesJob.fromJson({
  'id': 'job-1',
  'name': 'Morning digest',
  'prompt': 'Summarize the overnight notes',
  'schedule': '0 7 * * *',
  'deliver': deliver,
  'next_run_at': ?next?.toIso8601String(),
  if (status != null)
    'latest_execution': {'id': run, 'status': status, 'error': error},
})!;

final _options = HermesDeliveryOptions.build(
  targets: [
    {'id': 'local', 'name': 'Local (save only)'},
    {'id': 'telegram', 'name': 'Telegram', 'home_target_set': true},
  ],
  rooms: const [],
  roomProfile: 'ops',
);

final class _DesktopConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );
}

final class _ApiServerConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'synthetic-key',
  );
}

final class _Jobs extends HermesJobsController {
  _Jobs(this.jobs);

  List<HermesJob> jobs;
  final stops = <String>[];

  /// The run each Stop was for, as the page showed it.
  final stoppedRuns = <String?>[];
  int runCalls = 0;

  int refreshes = 0;

  /// Holds a create until completed.
  Completer<void>? createGate;

  /// One per Run Now, in the order they were asked for.
  final runs = <Completer<void>>[];
  Completer<void>? get running => runs.firstOrNull;
  final created = <String>[];
  final toggled = <(String, bool)>[];
  Future<HermesJobStopResult> Function() onStop = () async =>
      const HermesJobStopResult(cancelled: true, executionId: 'exec-1');

  /// While set, the list cannot be read.
  bool unread = false;

  @override
  Future<List<HermesJob>> build() {
    builds++;
    return reading(() async => unread ? throw Exception('unread') : jobs);
  }

  int builds = 0;

  @override
  Future<HermesJobStopResult> stopRun(String id, {String? run}) async {
    stops.add(id);
    stoppedRuns.add(run);
    final result = await onStop();
    // As the controller does: what held the Stop back is what is shown.
    if (result.endedBefore) state = AsyncData(jobs);
    return result;
  }

  @override
  Future<void> runNow(String id) {
    runCalls++;
    final run = Completer<void>();
    runs.add(run);
    return run.future;
  }

  /// Holds the answers to a switch, when set.
  Completer<void>? switching;

  @override
  Future<bool> setEnabled(String id, bool enabled) async {
    toggled.add((id, enabled));
    await switching?.future;
    jobs = [
      for (final job in jobs)
        HermesJob(
          id: job.id,
          name: job.name,
          prompt: job.prompt,
          schedule: job.schedule,
          enabled: enabled,
        ),
    ];
    state = AsyncData(jobs);
    return true;
  }

  /// Whether a created job comes back with its id, as a server names it.
  bool answersJob = true;
  final edits = <String>[];

  @override
  Future<HermesJob?> create({
    required String name,
    required String prompt,
    required String schedule,
    String? deliver,
    HermesJobCatchUp catchUp = HermesJobCatchUp.hermesDefault,
  }) async {
    created.add('$name|$prompt|$schedule|$deliver|${catchUp.name}');
    await createGate?.future;
    return answersJob
        ? HermesJob(
            id: 'job-new',
            name: name,
            prompt: prompt,
            schedule: schedule,
          )
        : null;
  }

  @override
  Future<void> edit(
    String id, {
    String? name,
    String? prompt,
    String? schedule,
    String? deliver,
    HermesJobCatchUp? catchUp,
  }) async {
    edits.add('$id|$name|$deliver');
  }

  /// A fresh list each time, as a real read is.
  @override
  Future<List<HermesJob>?> refreshQuietly() async {
    refreshes++;
    if (unread) return null;
    final fresh = [...jobs];
    state = AsyncData(fresh);
    return fresh;
  }

  /// Holds the answer to a delete, when set.
  Completer<void>? deleting;

  @override
  Future<void> delete(String id) async {
    final before = jobs;
    publish([...jobs]..removeWhere((job) => job.id == id));
    try {
      await deleting?.future;
    } catch (_) {
      publish(before);
      rethrow;
    }
  }

  @override
  void publish(List<HermesJob> next) {
    jobs = next;
    state = AsyncData(next);
  }
}

/// The connection the pages read; tests switch it to another server.
final class _Connection extends Notifier<HermesBackendService?> {
  @override
  HermesBackendService? build() => HermesApiService(
    config: const HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes-a.example',
      apiKey: 'synthetic-key',
    ),
  );

  void use(HermesBackendService service) => state = service;
}

final _connectionProvider =
    NotifierProvider<_Connection, HermesBackendService?>(_Connection.new);

/// The saved id of the connection in use, switched by a test.
final class _ConnectionId extends Notifier<String?> {
  @override
  String? build() => 'home';

  void use(String id) => state = id;
}

final _connectionIdProvider = NotifierProvider<_ConnectionId, String?>(
  _ConnectionId.new,
);

/// What the server lets the account do, changed by a test.
final class _Capabilities extends Notifier<HermesCapabilities> {
  @override
  HermesCapabilities build() => const HermesCapabilities();

  void use(HermesCapabilities capabilities) => state = capabilities;
}

final _capabilitiesProvider =
    NotifierProvider<_Capabilities, HermesCapabilities>(_Capabilities.new);

final class _Rig {
  _Rig(this.tester, this.container, this.jobs);

  final WidgetTester tester;
  final ProviderContainer container;
  final _Jobs jobs;

  HermesJobSettingsPages get module => container
      .read(settingsPageModulesProvider)
      .whereType<HermesJobSettingsPages>()
      .single;

  NativeSheetDetailConfig page(String id) =>
      container.read(settingsPagesProvider)[id]!;

  List<NativeSheetItemConfig> rows(String id) => [
    ...page(id).items,
    for (final section in page(id).sections) ...section.items,
  ];

  NativeSheetItemConfig? row(String pageId, String rowId) =>
      rows(pageId).where((row) => row.id == rowId).firstOrNull;

  String? get notice => page(hermesJobsPageId).announcement;

  NativeSheetItemConfig get listRow =>
      row(hermesJobsPageId, hermesJobPageId('job-1'))!;

  Iterable<String> get listActions =>
      listRow.rowActions.map((action) => action.id);

  Future<void> open(String id) async {
    if (container.read(settingsPagesProvider)[id] == null) {
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: id, title: ''),
      ]);
    }
    await settle(module.hydrate(id, _l10n));
  }

  Future<void> change(String id, [Object? value = true]) =>
      settle(module.handleChange(id, value, _l10n));

  /// Starts [id]'s change without waiting for it to end.
  void start(String id, [Object? value = true]) =>
      unawaited(module.handleChange(id, value, _l10n));

  Future<void> settle(Future<Object?> work) async {
    var done = false;
    unawaited(work.whenComplete(() => done = true));
    for (var i = 0; i < 500 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await work;
  }

  Future<void> frames([int count = 10]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  /// Leaves the pages so their reading again stops before the test ends.
  void leave() => module.settingsClosed();
}

const _stop = 'hermes-job.stop:job-1';
const _run = 'hermes-job.run:job-1';

/// Settings whose page updates wait, when a test holds [gate].
final class _GatedSurface extends SettingsSurface {
  _GatedSurface(super.ref);

  Completer<void>? gate;

  @override
  Future<bool> applyDetail(
    NativeSheetDetailConfig detail, {
    List<NativeSheetDetailConfig> detailSheets = const [],
  }) async {
    final applied = await super.applyDetail(detail, detailSheets: detailSheets);
    await gate?.future;
    return applied;
  }
}

Future<_Rig> _pump(
  WidgetTester tester,
  _Jobs jobs, {
  bool desktop = true,
  List<String>? runReads,
  // While it says so, no run history can be read.
  bool Function()? runsUnread,
  PushState? push,
  FakePushCoordinator? pushCoordinator,
  bool scheduledKind = true,
  // Each connection's delivery targets; home's are [_options] by default.
  Future<HermesDeliveryOptions?> Function(String? connection)? deliveryOptions,
}) async {
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      hermesConfigProvider.overrideWith(
        desktop ? _DesktopConfig.new : _ApiServerConfig.new,
      ),
      hermesJobsProvider.overrideWith(() => jobs),
      hermesCapabilitiesProvider.overrideWith(
        (ref) async => ref.watch(_capabilitiesProvider),
      ),
      hermesApiServiceProvider.overrideWith(
        (ref) => ref.watch(_connectionProvider),
      ),
      hermesActiveConnectionIdProvider.overrideWith(
        (ref) => ref.watch(_connectionIdProvider),
      ),
      hermesJobDeliveryOptionsProvider.overrideWith(
        (ref) async =>
            deliveryOptions?.call(ref.watch(_connectionIdProvider)) ?? _options,
      ),
      hermesJobRunsProvider.overrideWith((ref, jobId) async {
        runReads?.add(jobId);
        if (runsUnread?.call() ?? false) throw Exception('unread');
        return const [];
      }),
      settingsSurfaceProvider.overrideWith(_GatedSurface.new),
      appSettingsProvider.overrideWith(
        () => FixedSettings(
          AppSettings(notificationScheduledEnabled: scheduledKind),
        ),
      ),
      pushStateIfUsedProvider.overrideWithValue(push),
      if (pushCoordinator != null)
        pushCoordinatorProvider.overrideWith(() => pushCoordinator),
    ],
  );
  addTearDown(container.dispose);
  // Watched by the app's own Hermes UI, so it follows a switch at once.
  container.listen(hermesActiveConnectionIdProvider, (_, _) {});
  final rig = _Rig(tester, container, jobs);
  await rig.open(hermesJobsPageId);
  return rig;
}

void main() {
  // The app's localizations load this.
  setUpAll(initializeDateFormatting);

  group('stop', () {
    testWidgets('holds Stopping… until the run is cancelled', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final cancel = Completer<HermesJobStopResult>();
      jobs.onStop = () => cancel.future;
      final rig = await _pump(tester, jobs);
      check(rig.listRow.subtitle!).contains(_l10n.hermesJobRunning);

      rig.start(_stop);
      await rig.frames();
      check(jobs.stops).deepEquals(['job-1']);
      check(rig.listRow.subtitle!).contains(_l10n.hermesJobStopping);

      cancel.complete(
        const HermesJobStopResult(cancelled: true, executionId: 'exec-1'),
      );
      await rig.frames();
      // The run has not reached its cancel check yet.
      check(rig.listRow.subtitle!).contains(_l10n.hermesJobStopping);
      check(rig.notice).isNull();

      jobs.publish([
        _job(status: 'cancelled', error: 'cancelled on request (Stop)'),
      ]);
      await rig.frames();

      check(rig.notice).equals(_l10n.hermesJobStopped);
      check(rig.listActions).not((it) => it.contains(_stop));
      await rig.open(hermesJobPageId('job-1'));
      check(
        rig.rows(hermesJobPageId('job-1')).map((row) => row.title),
      ).contains(_l10n.hermesJobLastCancelled('cancelled on request (Stop)'));
      rig.leave();
    });

    testWidgets('reports a run that finished first', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final rig = await _pump(tester, jobs);

      // The run ends on its own before the cancel reaches it.
      jobs.jobs = [_job(status: 'completed')];
      await rig.change(_stop);
      await rig.frames();

      check(rig.notice).equals(_l10n.hermesJobFinishedBeforeStop);
      rig.leave();
    });

    testWidgets('names the run shown, and shows the one live now when that '
        'has ended', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final rig = await _pump(tester, jobs);
      jobs.jobs = [_job(run: 'exec-2', status: 'running')];
      jobs.onStop = () async =>
          const HermesJobStopResult(cancelled: false, endedBefore: true);

      await rig.change(_stop);
      await rig.frames();

      check(jobs.stoppedRuns).deepEquals(['exec-1']);
      check(rig.notice).equals(_l10n.hermesJobFinishedBeforeStop);
      check(rig.listRow.subtitle!)
        ..contains(_l10n.hermesJobRunning)
        ..not((it) => it.contains(_l10n.hermesJobStopping));

      await rig.change(_stop);
      await rig.frames();
      check(jobs.stoppedRuns).deepEquals(['exec-1', 'exec-2']);
      rig.leave();
    });

    testWidgets('a list read before the cancel is answered does not settle '
        'it', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final cancel = Completer<HermesJobStopResult>();
      jobs.onStop = () => cancel.future;
      final rig = await _pump(tester, jobs);

      rig.start(_stop);
      await rig.frames();
      // A poll sent before Stop answers with the job idle.
      jobs.publish([_job()]);
      await rig.frames();
      check(rig.notice).isNull();

      cancel.complete(
        const HermesJobStopResult(cancelled: true, executionId: 'exec-1'),
      );
      await rig.frames();
      check(rig.notice).equals(_l10n.hermesJobStopped);
      rig.leave();
    });

    for (final later in [false, true]) {
      testWidgets('a list that cannot be read ${later ? 'later' : 'after it'} '
          'offers Stop again', (tester) async {
        final jobs = _Jobs([_job(status: 'running')]);
        final rig = await _pump(tester, jobs);
        jobs.unread = !later;
        await rig.change(_stop);
        if (later) {
          check(rig.listRow.subtitle!).contains(_l10n.hermesJobStopping);
          jobs.unread = true;
          await tester.pump(const Duration(seconds: 3));
          await rig.frames();
        }

        check(rig.listRow.subtitle!)
          ..contains(_l10n.hermesJobRunning)
          ..not((it) => it.contains(_l10n.hermesJobStopping));
        check(rig.listActions).contains(_stop);
        rig.leave();
      });
    }

    testWidgets('a list that cannot be read keeps a Stop Hermes has not '
        'answered', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final cancel = Completer<HermesJobStopResult>();
      jobs.onStop = () => cancel.future;
      final rig = await _pump(tester, jobs);
      rig.start(_stop);
      await rig.frames();
      jobs.unread = true;
      await tester.pump(const Duration(seconds: 3));
      await rig.frames();

      check(rig.listRow.subtitle!).contains(_l10n.hermesJobStopping);
      check(jobs.stops).length.equals(1);
      cancel.complete(const HermesJobStopResult(cancelled: false));
      await rig.frames();
      rig.leave();
    });

    testWidgets('an idle list is read again, so a run started elsewhere '
        'shows Stop', (tester) async {
      final jobs = _Jobs([_job(status: 'completed')]);
      final rig = await _pump(tester, jobs);
      check(rig.listActions).not((it) => it.contains(_stop));

      // The scheduler starts the job; nothing on the page asked for it.
      jobs.jobs = [_job(status: 'running')];
      await tester.pump(const Duration(seconds: 16));
      await rig.frames();

      check(rig.listRow.subtitle!).contains(_l10n.hermesJobRunning);
      check(rig.listActions).contains(_stop);
      rig.leave();
    });

    testWidgets('a list left is no longer read', (tester) async {
      final jobs = _Jobs([_job(status: 'completed')]);
      final rig = await _pump(tester, jobs);
      rig.module.pageLeft(hermesJobsPageId);
      final reads = jobs.refreshes;

      jobs.jobs = [_job(status: 'running')];
      await tester.pump(const Duration(seconds: 16));
      await rig.frames();

      check(jobs.refreshes).equals(reads);
      check(rig.listActions).not((it) => it.contains(_stop));
    });

    testWidgets('leaving while Stop waits is safe', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final cancel = Completer<HermesJobStopResult>();
      jobs.onStop = () => cancel.future;
      final rig = await _pump(tester, jobs);

      rig.start(_stop);
      await rig.frames();
      rig.leave();
      cancel.complete(const HermesJobStopResult(cancelled: false));
      await rig.frames();
      await tester.pump(const Duration(seconds: 5));

      check(tester.takeException()).isNull();
    });

    testWidgets('a reply from the previous connection is ignored', (
      tester,
    ) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final answer = Completer<void>();
      jobs.onStop = () async {
        await answer.future;
        throw const HermesJobStopUnsupportedException();
      };
      final rig = await _pump(tester, jobs);

      rig.start(_stop);
      await rig.frames();
      rig.container.read(_connectionIdProvider.notifier).use('work');
      rig.container
          .read(_connectionProvider.notifier)
          .use(
            HermesApiService(
              config: const HermesConfig(
                enabled: true,
                baseUrl: 'https://hermes-b.example',
                apiKey: 'synthetic-key',
              ),
            ),
          );
      await rig.frames();
      answer.complete();
      await rig.frames();

      check(rig.notice).not((it) => it.equals(_l10n.hermesJobStopUnsupported));
      check(rig.listActions).contains(_stop);
      rig.leave();
    });

    testWidgets('a Run Now answered after another connection took over '
        'says nothing of it', (tester) async {
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs);

      rig.start(_run);
      await rig.frames();
      rig.container.read(_connectionIdProvider.notifier).use('work');
      rig.container
          .read(_connectionProvider.notifier)
          .use(
            HermesApiService(
              config: const HermesConfig(
                enabled: true,
                baseUrl: 'https://hermes-b.example',
                apiKey: 'synthetic-key',
              ),
            ),
          );
      await rig.frames();
      jobs.running!.complete();
      await rig.frames();

      check(rig.notice).not((it) => it.equals(_l10n.hermesJobStarted));
      rig.leave();
    });

    testWidgets("a Run Now from before a switch away and back leaves the "
        "newer one's row waiting", (tester) async {
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs);
      final ids = rig.container.read(_connectionIdProvider.notifier);

      rig.start(_run);
      await rig.frames();
      ids.use('work');
      await rig.frames();
      ids.use('home');
      await rig.frames();
      rig.start(_run);
      await rig.frames();
      check(jobs.runs).length.equals(2);

      jobs.runs.first.complete();
      await rig.frames();
      // The second is still on its way: no Run Now to send it twice, and
      // Stop still offered for it.
      check(rig.listActions).not((it) => it.contains(_run));
      check(rig.listActions).contains(_stop);

      jobs.runs.last.complete();
      await rig.frames();
      check(rig.listActions).contains(_run);
      rig.leave();
    });

    testWidgets('a Run Now is not sent to a connection switched to while '
        'its row was drawn waiting', (tester) async {
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs);
      final surface =
          rig.container.read(settingsSurfaceProvider) as _GatedSurface;
      final gate = surface.gate = Completer<void>();

      rig.start(_run);
      await rig.frames();
      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();
      surface.gate = null;
      gate.complete();
      await rig.frames();

      check(jobs.runCalls).equals(0);
      rig.leave();
    });

    testWidgets('a Stop is not sent to a connection switched to while its '
        'row was drawn waiting', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final rig = await _pump(tester, jobs);
      final surface =
          rig.container.read(settingsSurfaceProvider) as _GatedSurface;
      final gate = surface.gate = Completer<void>();

      rig.start(_stop);
      await rig.frames();
      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();
      surface.gate = null;
      gate.complete();
      await rig.frames();

      check(jobs.stops).isEmpty();
      rig.leave();
    });

    testWidgets("a job page shows the new connection's history after a "
        'switch', (tester) async {
      final reads = <String>[];
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs, runReads: reads);
      await rig.open(hermesJobPageId('job-1'));
      final before = reads.length;

      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();

      check(reads.length).isGreaterThan(before);
      rig.leave();
    });

    testWidgets('a run that came and went between two reads of the list '
        'reads the history again', (tester) async {
      final reads = <String>[];
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs, runReads: reads);
      await rig.open(hermesJobPageId('job-1'));
      final before = reads.length;

      jobs.publish([_job(status: 'completed')]);
      await rig.frames();

      check(reads.length).isGreaterThan(before);
      rig.leave();
    });

    testWidgets('a Run Now that fails across a token refresh still says so', (
      tester,
    ) async {
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs);

      rig.start(_run);
      await rig.frames();
      // The same connection, its client rebuilt with new tokens.
      rig.container
          .read(_connectionProvider.notifier)
          .use(
            HermesApiService(
              config: const HermesConfig(
                enabled: true,
                baseUrl: 'https://hermes.example',
                apiKey: 'synthetic-key',
              ),
            ),
          );
      await rig.frames();
      jobs.running!.completeError(StateError('offline'));
      await rig.frames();

      check(rig.notice).equals(_l10n.hermesJobRunFailed);
      rig.leave();
    });

    testWidgets('says when nothing is in flight', (tester) async {
      final jobs = _Jobs([_job(status: 'claimed')]);
      jobs.onStop = () async => const HermesJobStopResult(cancelled: false);
      final rig = await _pump(tester, jobs);

      await rig.change(_stop);

      check(rig.notice).equals(_l10n.hermesJobNothingToStop);
      check(rig.listActions).contains(_stop);
      rig.leave();
    });

    testWidgets('a Stop asked for before a Run Now was sent starts nothing', (
      tester,
    ) async {
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs);
      final surface =
          rig.container.read(settingsSurfaceProvider) as _GatedSurface;
      final gate = surface.gate = Completer<void>();

      rig.start(_run);
      await rig.frames();
      surface.gate = null;
      rig.start(_stop);
      await rig.frames();
      gate.complete();
      await rig.frames();

      check(jobs.runCalls).equals(0);
      rig.leave();
    });

    testWidgets('a Run now withdrawn before it was sent reads stopped', (
      tester,
    ) async {
      final jobs = _Jobs([_job(status: 'claimed')]);
      jobs.onStop = () async =>
          const HermesJobStopResult(cancelled: true, beforeStart: true);
      final rig = await _pump(tester, jobs);

      await rig.change(_stop);

      check(rig.notice).equals(_l10n.hermesJobStopped);
      check(rig.listRow.subtitle!)
          .not((it) => it.contains(_l10n.hermesJobStopping));
      rig.leave();
    });

    testWidgets('asks for an update on an older Hermes', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      jobs.onStop = () async => throw const HermesJobStopUnsupportedException();
      final rig = await _pump(tester, jobs);

      await rig.change(_stop);

      check(rig.notice).equals(_l10n.hermesJobStopUnsupported);
      check(rig.listActions).not((it) => it.contains(_stop));
      rig.leave();
    });

    testWidgets('is not offered by the API server', (tester) async {
      final jobs = _Jobs([_job(status: 'running')]);
      final rig = await _pump(tester, jobs, desktop: false);

      check(rig.listActions).not((it) => it.contains(_stop));
      check(rig.listRow.subtitle!)
          .not((it) => it.contains(_l10n.hermesJobRunning));
      rig.leave();
    });
  });

  for (final (how, desktop) in [
    ('while the page stays open', true),
    ('as the page is opened again', false),
  ]) {
    testWidgets('a list that could not be read is read again $how', (
      tester,
    ) async {
      final jobs = _Jobs([_job()])..unread = true;
      final rig = await _pump(tester, jobs, desktop: desktop);
      check(
        rig.rows(hermesJobsPageId).map((row) => row.title),
      ).contains(_l10n.hermesJobLoadFailed);

      jobs.unread = false;
      if (desktop) {
        await tester.pump(const Duration(seconds: 16));
        await rig.frames();
      } else {
        rig.module.pageLeft(hermesJobsPageId);
        await rig.open(hermesJobsPageId);
      }
      check(rig.row(hermesJobsPageId, hermesJobPageId('job-1'))).isNotNull();
      rig.leave();
    });
  }

  testWidgets('rows from before a reload that failed are read again as the '
      'page is opened', (tester) async {
    final jobs = _Jobs([_job()]);
    final rig = await _pump(tester, jobs, desktop: false);
    // Settings stays open on another page.
    rig.container.listen(settingsPageModulesProvider, (_, _) {});
    rig.module.pageLeft(hermesJobsPageId);
    // Deleted, and the list after it could not be read.
    jobs
      ..unread = true
      ..jobs = [];
    rig.container.invalidate(hermesJobsProvider);
    await rig.frames();
    jobs.unread = false;

    await rig.open(hermesJobsPageId);
    await rig.frames();
    check(rig.row(hermesJobsPageId, hermesJobPageId('job-1'))).isNull();
    rig.leave();
  });

  testWidgets('a list that could not be read is left alone once the pages are '
      'left, though the app still follows it', (tester) async {
    final jobs = _Jobs([_job()])..unread = true;
    final rig = await _pump(tester, jobs, desktop: false);
    // The settings controller listens for as long as the app runs.
    rig.container.listen(settingsPageModulesProvider, (_, _) {});
    await tester.pump(const Duration(seconds: 16));
    final looked = jobs.builds;
    check(looked).isGreaterThan(1);

    rig.leave();
    await tester.pump(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    check(jobs.builds).equals(looked);
  });

  testWidgets('an open history that could not be read is read again with the '
      'list', (tester) async {
    final jobs = _Jobs([_job()]);
    var unread = true;
    final reads = <String>[];
    final rig = await _pump(
      tester,
      jobs,
      runReads: reads,
      runsUnread: () => unread,
    );
    final page = hermesJobPageId('job-1');
    await rig.open(page);
    await rig.frames();
    Iterable<String> titles() => rig.rows(page).map((row) => row.title);
    check(titles()).contains(_l10n.hermesJobRunsLoadFailed);

    // The gateway still gone: the list fails, and the history is not asked.
    jobs.unread = true;
    final asked = reads.length;
    await tester.pump(const Duration(seconds: 16));
    await rig.frames();
    check(reads).length.equals(asked);

    jobs.unread = false;
    unread = false;
    await tester.pump(const Duration(seconds: 16));
    await rig.frames();
    check(titles()).not((it) => it.contains(_l10n.hermesJobRunsLoadFailed));
    check(reads).length.equals(asked + 1);
    await tester.pump(const Duration(seconds: 16));
    check(reads).length.equals(asked + 1);
    rig.leave();
  });

  testWidgets('the history of a job deleted elsewhere is no longer asked '
      'for', (tester) async {
    final jobs = _Jobs([_job()]);
    final reads = <String>[];
    final rig = await _pump(
      tester,
      jobs,
      runReads: reads,
      runsUnread: () => true,
    );
    await rig.open(hermesJobPageId('job-1'));
    await rig.frames();
    final asked = reads.length;

    jobs.jobs = [];
    await tester.pump(const Duration(seconds: 16));
    await tester.pump(const Duration(seconds: 16));
    await rig.frames();
    check(reads).length.equals(asked);
    rig.leave();
  });

  testWidgets('Run Now holds the job until its run ends, then says it '
      'started', (tester) async {
    final jobs = _Jobs([_job()]);
    final rig = await _pump(tester, jobs);

    rig.start(_run);
    rig.start(_run);
    await rig.frames();

    check(jobs.runCalls).equals(1);
    check(rig.listRow.pending).equals(true);
    check(rig.listActions).not((it) => it.contains(_run));

    jobs.running!.complete();
    await rig.frames();
    check(rig.notice).equals(_l10n.hermesJobStarted);
    rig.leave();
  });

  testWidgets('Run Now does not hold the rows behind it while the run '
      'waits', (tester) async {
    final jobs = _Jobs([_job()]);
    final rig = await _pump(tester, jobs);

    // Answered at once, though the run itself is still on its way.
    await rig.change(_run);
    check(jobs.runCalls).equals(1);
    check(rig.listRow.pending).equals(true);

    jobs.running!.complete();
    await rig.frames();
    check(rig.notice).equals(_l10n.hermesJobStarted);
    rig.leave();
  });

  testWidgets("a job's menu pauses it, and a paused job's resumes it", (
    tester,
  ) async {
    final jobs = _Jobs([_job()]);
    final rig = await _pump(tester, jobs);
    NativeSheetRowAction? action(String label) => rig.listRow.rowActions
        .where((action) => action.label == label)
        .firstOrNull;
    check(action(_l10n.hermesJobResume)).isNull();

    await rig.change(action(_l10n.hermesJobPause)!.id);
    check(jobs.toggled).deepEquals([('job-1', false)]);
    check(rig.notice).equals(_l10n.hermesJobPausedSuccess);

    await rig.change(action(_l10n.hermesJobResume)!.id);
    check(jobs.toggled).deepEquals([('job-1', false), ('job-1', true)]);
    check(rig.notice).equals(_l10n.hermesJobResumed);

    // One on its way holds nothing back.
    jobs.toggled.clear();
    final held = jobs.switching = Completer<void>();
    await rig.change(hermesJobRowId('enabled', 'job-1', 'off'));
    await rig.change(hermesJobRowId('enabled', 'job-1', 'on'));
    check(rig.listRow.pending).isNull();
    held.complete();
    await rig.frames();
    check(jobs.toggled).deepEquals([('job-1', false), ('job-1', true)]);
    rig.leave();
  });

  testWidgets('a job deleted on its page leaves it at once, and is said by '
      'name when that is refused', (tester) async {
    final jobs = _Jobs([_job()])..deleting = Completer<void>();
    final rig = await _pump(tester, jobs);
    await rig.open(hermesJobPageId('job-1'));
    await rig.change('hermes-job.delete:job-1');
    check(
      rig.container.read(settingsPagesProvider).closeRequests.keys,
    ).contains(hermesJobPageId('job-1'));
    check(rig.row(hermesJobsPageId, hermesJobPageId('job-1'))).isNull();

    jobs.deleting!.completeError(Exception('refused'));
    await rig.frames();
    check(rig.listRow).isNotNull();
    check(rig.notice).equals(_l10n.deleteRefused(_job().displayName));
    rig.leave();
  });

  testWidgets("a job's page says its schedule and next run on the device's "
      'clock', (tester) async {
    tester.platformDispatcher.alwaysUse24HourFormatTestValue = true;
    addTearDown(tester.platformDispatcher.clearAlwaysUse24HourTestValue);
    final jobs = _Jobs([_job(next: DateTime(2026, 12, 28, 7))]);
    final rig = await _pump(tester, jobs);
    final page = hermesJobPageId('job-1');
    await rig.open(page);

    String? value(String id) =>
        rig.rows(page).singleWhere((row) => row.id == '$page-$id').subtitle;
    check(value('schedule')).equals('Every day at 07:00\n0 7 * * *');
    check(value('next')).equals('Dec 28, 2026 07:00');
    rig.leave();
  });

  testWidgets("a job's page names each delivery target", (tester) async {
    final jobs = _Jobs([
      _job(deliver: 'local,bot-chat:research,room:standup@ops'),
    ]);
    final rig = await _pump(tester, jobs);
    final page = hermesJobPageId('job-1');
    await rig.open(page);

    check(
      rig.rows(page).singleWhere((row) => row.id == '$page-delivery').subtitle,
    ).equals('Save in Hermes, Bot Chat: research, Group Chat: standup');
    rig.leave();
  });

  testWidgets('the list offers no changes once the server says the account '
      'may not make them', (tester) async {
    final rig = await _pump(tester, _Jobs([_job()]));
    check(rig.page(hermesJobsPageId).sections.first.footer).isNull();

    rig.container
        .read(_capabilitiesProvider.notifier)
        .use(const HermesCapabilities(jobsAdmin: false));
    await rig.frames();

    check(rig.page(hermesJobsPageId).sections.first.footer)
        .equals(_l10n.hermesJobAdminDisabled);
    rig.leave();
  });

  group('editor', () {
    const key = hermesNewJobKey;
    final editor = hermesJobEditorPageId(null);
    String field(String name) => hermesJobRowId(name, key);

    testWidgets('a new job is checked, then added with its delivery and '
        'policy', (tester) async {
      final jobs = _Jobs([]);
      final rig = await _pump(tester, jobs);
      await rig.open(editor);

      await rig.change(field('save'));
      check(jobs.created).isEmpty();
      List<String> refused() => [
        for (final row in rig.rows(editor))
          if (row.id.endsWith('-error') && row.destructive) row.title,
      ];
      check(refused()).deepEquals(List.filled(3, _l10n.requiredFieldHelper));
      await rig.change(field('name'), 'Evening review');
      await rig.change(field('prompt'), 'List what changed today');
      await rig.change(field('schedule'), 'whenever');
      check(refused()).deepEquals([_l10n.hermesJobScheduleInvalid]);
      await rig.change(field('schedule'), '0 18 * * *');
      check(refused()).isEmpty();
      await rig.open('$hermesJobDeliveryPagePrefix$key');
      await rig.change(hermesJobRowId('deliver', key, 'telegram'), true);
      check(rig.page(editor).edited).isTrue();
      await rig.change(field('catch-up'), HermesJobCatchUp.skip.name);
      await rig.change(field('save'));

      check(jobs.created).deepEquals([
        'Evening review|List what changed today|0 18 * * *|local,telegram|skip',
      ]);
      check(rig.notice).equals(_l10n.hermesJobCreated);
      // New can be tapped again straight away.
      check(rig.row(hermesJobsPageId, editor)!.disabled).isFalse();
      rig.leave();
    });

    testWidgets('the last target cannot be turned off', (tester) async {
      final jobs = _Jobs([]);
      final rig = await _pump(tester, jobs);
      await rig.open(editor);
      final deliver = '$hermesJobDeliveryPagePrefix$key';
      await rig.open(deliver);

      check(rig.row(deliver, hermesJobRowId('deliver', key, 'local'))!.disabled)
          .isTrue();
      rig.leave();
    });
  });

  group('Notify me', () {
    const key = hermesNewJobKey;
    final editor = hermesJobEditorPageId(null);
    String field(String name, [String k = key]) => hermesJobRowId(name, k);

    PushState push(PushStatus status, {bool enabled = true}) => PushState(
      enabled: enabled,
      relayConfigured: true,
      targets: {
        PushTarget.hermesScope('home'): PushTargetState(
          target: const HermesPushTarget(
            connectionId: 'home',
            label: 'Home Hermes',
            baseUrl: 'https://hermes-a.example',
            mode: HermesBackendMode.desktopGateway,
          ),
          status: status,
        ),
      },
    );

    Future<void> fill(_Rig rig) async {
      await rig.change(field('name'), 'Daily');
      await rig.change(field('prompt'), 'Summarize');
      await rig.change(field('schedule'), '0 7 * * *');
    }

    testWidgets('a new job notifies by default when push reaches the '
        'connection', (tester) async {
      final jobs = _Jobs([]);
      final state = push(PushStatus.on);
      final fake = FakePushCoordinator(state);
      final rig = await _pump(tester, jobs, push: state, pushCoordinator: fake);
      await rig.open(editor);
      check(rig.row(editor, field('notify'))!.value).equals(true);

      await fill(rig);
      await rig.change(field('save'));

      check(fake.calls).deepEquals(['setHermesJobNotify home job-new true']);
      check(rig.notice).equals(_l10n.hermesJobCreated);
      rig.leave();
    });

    testWidgets('a job made as another connection takes over still gets its '
        'notifications', (tester) async {
      final jobs = _Jobs([])..createGate = Completer<void>();
      final state = push(PushStatus.on);
      final fake = FakePushCoordinator(state);
      final rig = await _pump(tester, jobs, push: state, pushCoordinator: fake);
      await rig.open(editor);
      await fill(rig);

      rig.start(field('save'));
      await rig.frames();
      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();
      jobs.createGate!.complete();
      await rig.frames();

      check(jobs.created).length.equals(1);
      check(fake.calls).deepEquals(['setHermesJobNotify home job-new true']);
      rig.leave();
    });

    testWidgets('none until push works for the connection, or while it is '
        'off', (tester) async {
      for (final state in [
        push(PushStatus.needsHermesPlugin),
        push(PushStatus.on, enabled: false),
        null,
      ]) {
        final jobs = _Jobs([]);
        final fake = FakePushCoordinator(state ?? const PushState());
        final rig = await _pump(
          tester,
          jobs,
          push: state,
          pushCoordinator: fake,
        );
        await rig.open(editor);
        check(rig.row(editor, field('notify'))).isNull();
        await fill(rig);
        await rig.change(field('save'));
        check(fake.calls).isEmpty();
        rig.leave();
      }
    });

    testWidgets('with Scheduled tasks off it is off and says why', (
      tester,
    ) async {
      final state = push(PushStatus.on);
      final fake = FakePushCoordinator(state);
      final rig = await _pump(
        tester,
        _Jobs([]),
        push: state,
        pushCoordinator: fake,
        scheduledKind: false,
      );
      await rig.open(editor);

      final row = rig.row(editor, field('notify'))!;
      check(row.value).equals(false);
      check(row.disabled).isTrue();
      check(row.subtitle).equals(_l10n.hermesJobNotifyNeedsScheduled);
      await fill(rig);
      await rig.change(field('save'));
      check(fake.calls).isEmpty();
      rig.leave();
    });

    testWidgets('a created job the server did not name says notify failed', (
      tester,
    ) async {
      final jobs = _Jobs([])..answersJob = false;
      final state = push(PushStatus.on);
      final rig = await _pump(
        tester,
        jobs,
        push: state,
        pushCoordinator: FakePushCoordinator(state),
      );
      await rig.open(editor);
      await fill(rig);
      await rig.change(field('save'));

      check(jobs.created).length.equals(1);
      check(rig.notice).equals(_l10n.hermesJobCreatedNotifyFailed);
      rig.leave();
    });

    testWidgets('editing a job turns it on, and a failed step says the job '
        'was saved', (tester) async {
      final jobs = _Jobs([_job()]);
      final state = push(PushStatus.on);
      final fake = FakePushCoordinator(state)..jobNotifyError = StateError('x');
      final rig = await _pump(tester, jobs, push: state, pushCoordinator: fake);
      final edit = hermesJobEditorPageId('job-1');
      final k = Uri.encodeComponent('job-1');
      await rig.open(edit);
      check(rig.row(edit, field('notify', k))!.value).equals(false);

      await rig.change(field('notify', k), true);
      await rig.change(field('save', k));

      check(jobs.edits).length.equals(1);
      check(fake.calls).deepEquals(['setHermesJobNotify home job-1 true']);
      check(rig.notice).equals(_l10n.hermesJobUpdatedNotifyFailed);
      rig.leave();
    });

    testWidgets("Deliver To leaves Conduit's target out and a save keeps it", (
      tester,
    ) async {
      final jobs = _Jobs([_job(deliver: 'local,conduit')]);
      final rig = await _pump(tester, jobs);
      final k = Uri.encodeComponent('job-1');
      await rig.open(hermesJobEditorPageId('job-1'));
      final deliver = '$hermesJobDeliveryPagePrefix$k';
      await rig.open(deliver);
      check(rig.row(deliver, hermesJobRowId('deliver', k, 'conduit'))).isNull();

      await rig.change(hermesJobRowId('deliver', k, 'telegram'), true);
      await rig.change(field('save', k));

      check(jobs.edits)
          .deepEquals(['job-1|Morning digest|local,telegram,conduit']);
      rig.leave();
    });

    testWidgets('a save answered after a switch says nothing on the new '
        'connection', (tester) async {
      final jobs = _Jobs([])..createGate = Completer<void>();
      final rig = await _pump(tester, jobs);
      await rig.open(editor);
      await fill(rig);

      rig.start(field('save'));
      await rig.frames();
      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();
      jobs.createGate!.complete();
      await rig.frames();

      check(jobs.created).length.equals(1);
      check(rig.notice).not((it) => it.equals(_l10n.hermesJobCreated));
      // The job was made: its editor closes rather than offer Save again.
      check(rig.container.read(settingsPagesProvider).closeRequests[editor])
          .equals(1);

      // Back on the first connection, a Save has nothing to make twice.
      rig.container.read(_connectionIdProvider.notifier).use('home');
      await rig.frames();
      await rig.change(field('save'));
      check(jobs.created).length.equals(1);
      rig.leave();
    });

    testWidgets('a job is not made on a connection switched to meanwhile', (
      tester,
    ) async {
      final jobs = _Jobs([]);
      final rig = await _pump(tester, jobs);
      await rig.open(editor);
      await fill(rig);

      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.change(field('save'));

      check(jobs.created).isEmpty();
      check(rig.page(editor).announcement).equals(_l10n.hermesJobCreateFailed);
      rig.leave();
    });
  });

  testWidgets('an open job page reads its history again once Run Now '
      'started', (tester) async {
    final reads = <String>[];
    final jobs = _Jobs([_job()]);
    final rig = await _pump(tester, jobs, runReads: reads);
    await rig.open(hermesJobPageId('job-1'));
    await rig.frames();
    final before = reads.length;

    rig.start(_run);
    await rig.frames();
    jobs.running!.complete();
    await rig.frames();

    check(reads.length).isGreaterThan(before);
    rig.leave();
  });

  testWidgets('an editor draws each change, and set back holds no edit', (tester) async {
    final editor = hermesJobEditorPageId('job-1');
    final rig = await _pump(tester, _Jobs([_job()]));
    await rig.open(editor);
    Object? shown(String id) => rig.row(editor, hermesJobRowId(id, 'job-1'))!.value;
    final opened = {for (final id in ['name', 'prompt', 'schedule']) id: shown(id)};
    for (final text in [{...opened, 'name': 'Renamed', 'prompt': 'Again'}, opened]) {
      for (final id in text.keys) {
        await rig.change(hermesJobRowId(id, 'job-1'), text[id]);
        check(shown(id)).equals(text[id]);
      }
      check(rig.page(editor).edited).equals(text != opened);
    }
    rig.leave();
  });

  testWidgets("an agent whose id is 'new' opens its own editor", (
    tester,
  ) async {
    final jobs = _Jobs([
      const HermesJob(
        id: 'new',
        name: 'Night owl',
        prompt: 'Summarize',
        schedule: '0 7 * * *',
      ),
    ]);
    final rig = await _pump(tester, jobs);
    final editor = hermesJobEditorPageId('new');
    await rig.open(editor);

    check(
      rig
          .row(editor, hermesJobRowId('name', Uri.encodeComponent('new')))
          ?.value,
    ).equals('Night owl');
    rig.leave();
  });

  group('after a switch to another connection', () {
    testWidgets("a Deliver To page offers none of the last connection's "
        'targets', (tester) async {
      final work = Completer<HermesDeliveryOptions?>();
      final jobs = _Jobs([]);
      final rig = await _pump(
        tester,
        jobs,
        deliveryOptions: (connection) async =>
            connection == 'work' ? work.future : _options,
      );
      const key = hermesNewJobKey;
      final delivery = '$hermesJobDeliveryPagePrefix$key';
      final telegram = hermesJobRowId('deliver', key, 'telegram');
      await rig.open(hermesJobEditorPageId(null));
      await rig.frames();
      await rig.open(delivery);
      check(rig.row(delivery, telegram)).isNotNull();

      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();
      await rig.open(delivery);

      check(rig.row(delivery, telegram)).isNull();
      work.complete(null);
      await rig.frames();
      rig.leave();
    });

    testWidgets("an editor opened before it neither offers nor takes the new "
        "one's targets", (tester) async {
      final work = HermesDeliveryOptions.build(
        targets: [
          {'id': 'local', 'name': 'Local (save only)'},
          {'id': 'slack', 'name': 'Slack', 'home_target_set': true},
        ],
        rooms: const [],
        roomProfile: 'ops',
      );
      final jobs = _Jobs([_job()]);
      final rig = await _pump(
        tester,
        jobs,
        deliveryOptions: (connection) async =>
            connection == 'work' ? work : _options,
      );
      const key = 'job-1';
      final editor = hermesJobEditorPageId('job-1');
      final delivery = '$hermesJobDeliveryPagePrefix$key';
      final slack = hermesJobRowId('deliver', key, 'slack');
      await rig.open(editor);
      await rig.frames();

      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.frames();
      await rig.open(delivery);
      check(rig.row(delivery, slack)).isNull();
      await rig.change(slack, true);

      // Back on the first connection, its save sends none of the other's.
      rig.container.read(_connectionIdProvider.notifier).use('home');
      await rig.frames();
      await rig.change(hermesJobRowId('save', key));
      check(jobs.edits.join()).not((it) => it.contains('slack'));
      rig.leave();
    });

    testWidgets('an edit made before it is not sent to the new one', (
      tester,
    ) async {
      final jobs = _Jobs([_job()]);
      final rig = await _pump(tester, jobs);
      final editor = hermesJobEditorPageId('job-1');
      await rig.open(editor);
      await rig.change(hermesJobRowId('name', 'job-1'), 'Renamed');

      rig.container.read(_connectionIdProvider.notifier).use('work');
      await rig.change(hermesJobRowId('save', 'job-1'));

      check(jobs.edits).isEmpty();
      check(rig.page(editor).announcement).equals(_l10n.hermesJobUpdateFailed);
      rig.leave();
    });
  });
}
