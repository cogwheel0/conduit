import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/hermes/widgets/hermes_jobs_sheet.dart';
import 'package:conduit/features/hermes/widgets/hermes_list_look.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/sheet_handle.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Schedule validation and wording moved to conduit_core
  // (hermes_schedule_validation_test.dart, hermes_schedule_format_test.dart).

  test('job mutations fail when the Hermes service is unavailable', () async {
    final container = ProviderContainer(
      overrides: [hermesApiServiceProvider.overrideWithValue(null)],
    );
    addTearDown(container.dispose);
    await container.read(hermesJobsProvider.future);
    final controller = container.read(hermesJobsProvider.notifier);

    await expectLater(
      controller.create(
        name: 'Daily summary',
        prompt: 'Summarize updates',
        schedule: '0 9 * * *',
      ),
      throwsStateError,
    );
    await expectLater(
      controller.edit('job-1', prompt: 'Updated prompt'),
      throwsStateError,
    );
    await expectLater(controller.setEnabled('job-1', false), throwsStateError);
    await expectLater(controller.runNow('job-1'), throwsStateError);
    await expectLater(controller.delete('job-1'), throwsStateError);
  });

  testWidgets('jobs sheet shows polished timing details and toggles a job', (
    tester,
  ) async {
    final controller = _PendingJobsController();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hermesJobsProvider.overrideWith(() => controller),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(),
          ),
        ],
        child: const MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          home: Scaffold(body: SizedBox(height: 640, child: HermesJobsSheet())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Every day at 9:00 AM'), findsOneWidget);
    expect(find.text('0 9 * * *'), findsOneWidget);
    expect(find.text('Summarize updates'), findsOneWidget);

    final toggle = tester.widget<AdaptiveSwitch>(find.byType(AdaptiveSwitch));
    toggle.onChanged!(false);
    toggle.onChanged!(true);
    await tester.pump();
    expect(find.byType(AdaptiveSwitch), findsOneWidget);
    await tester.pumpAndSettle();

    check(controller.toggleCalls)
        .deepEquals([('job-1', false), ('job-1', true)]);
  });

  testWidgets('jobs sheet says a schedule in the language of the app', (
    tester,
  ) async {
    tester.platformDispatcher.alwaysUse24HourFormatTestValue = true;
    addTearDown(tester.platformDispatcher.clearAlwaysUse24HourTestValue);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hermesJobsProvider.overrideWith(_PendingJobsController.new),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('de'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: conduitLocalizationsDelegates,
          home: Scaffold(body: SizedBox(height: 640, child: HermesJobsSheet())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Täglich um 09:00'), findsOneWidget);
    expect(find.text('Nächste Ausführung nicht gemeldet'), findsOneWidget);
  });

  Future<Rect> openJobsSheet(
    WidgetTester tester,
    HermesJobsController Function() controller,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 34);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hermesJobsProvider.overrideWith(controller),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(),
          ),
        ],
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          localizationsDelegates: conduitLocalizationsDelegates,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showHermesJobsSheet(context),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    return tester.getRect(find.byType(ConduitModalSheetSurface));
  }

  testWidgets('the opened jobs sheet scrolls a long list within its height', (
    tester,
  ) async {
    final surface = await openJobsSheet(tester, _ManyJobsController.new);

    check(surface.height).isCloseTo(874 * 0.78, 0.01);
    check(surface.bottom).equals(874);
    check(tester.getTopLeft(find.byType(SheetHandle)).dy).equals(surface.top);
    expect(find.text('Schedule 1').hitTestable(), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Schedule 20'),
      300,
      scrollable: find.descendant(
        of: find.byType(HermesJobsSheet),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Schedule 20').hitTestable(), findsOneWidget);
    check(tester.getRect(find.byType(HermesJobsSheet)).bottom)
        .isLessOrEqual(874 - 34);
  });

  testWidgets('the jobs sheet stays for a tapped notification until every job '
      'being switched is, and says which could not be', (tester) async {
    final jobs = _ManyJobsController();
    await openJobsSheet(tester, () => jobs);
    for (final id in ['job-1', 'job-2']) {
      await tester.tap(
        find.descendant(
          of: find.byKey(ValueKey('hermes-job-sheet-$id')),
          matching: find.byType(AdaptiveSwitch),
        ),
      );
      await tester.pump();
    }
    check(jobs.switching.keys).deepEquals(['job-1', 'job-2']);

    // Out of sight, their rows are gone from the list.
    await tester.drag(find.text('Schedule 3'), const Offset(0, -3000));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Schedule 1'), findsNothing);
    check(NavigationService.closeOverChat()).isFalse();

    jobs.switching['job-1']!.complete(true);
    await tester.pump();
    check(NavigationService.closeOverChat()).isFalse();
    jobs.switching['job-2']!.completeError(StateError('not paused'));
    await tester.pump();
    await tester.pump();
    expect(
      find.text(AppLocalizationsEn().hermesJobPauseFailed),
      findsOneWidget,
    );
    check(NavigationService.closeOverChat()).isTrue();
    await tester.pumpAndSettle();
    expect(find.byType(HermesJobsSheet), findsNothing);
  });

  testWidgets('the opened jobs sheet is no taller than one schedule needs', (
    tester,
  ) async {
    final surface = await openJobsSheet(tester, _PendingJobsController.new);

    expect(find.text('Daily summary').hitTestable(), findsOneWidget);
    check(surface.height).isLessThan(874 / 2);
    check(surface.bottom).equals(874);
  });

  testWidgets('a sheet opened after its list failed reads it again', (
    tester,
  ) async {
    final jobs = _UnreadJobsController();
    final container = ProviderContainer(
      overrides: [
        hermesJobsProvider.overrideWith(() => jobs),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(),
        ),
      ],
    );
    addTearDown(container.dispose);
    late BuildContext context;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Builder(
            builder: (built) {
              context = built;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    // As the sidebar's tile holds it.
    final tile = container.listen(hermesJobsProvider, (_, _) {});
    await tester.pump();
    check(container.read(hermesJobsProvider).hasError).isTrue();

    jobs.unread = false;
    unawaited(showHermesJobsSheet(context));
    await tester.pumpAndSettle();
    expect(find.text('Daily summary'), findsOneWidget);
    tile.close();
  });

  testWidgets('the list is asked again while the drawer that shows it is '
      'open, and not while it is closed', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    final jobs = _UnreadJobsController();
    final drawer = GlobalKey<ResponsiveDrawerLayoutState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [hermesJobsProvider.overrideWith(() => jobs)],
        child: MaterialApp(
          home: ResponsiveDrawerLayout(
            key: drawer,
            drawer: HermesJobsLook(
              child: Consumer(
                builder: (_, ref, _) {
                  ref.watch(hermesJobsProvider);
                  return const SizedBox();
                },
              ),
            ),
            child: const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 10));
    check(jobs.builds).equals(1);
    await tester.pump(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    check(jobs.builds).equals(1);

    drawer.currentState!.open();
    await tester.pumpAndSettle();
    check(jobs.builds).equals(2);
    await tester.pump(const Duration(seconds: 16));
    await tester.pump();
    check(jobs.builds).equals(3);

    drawer.currentState!.close();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    check(jobs.builds).equals(3);
  });

  testWidgets('the native sheet that opened without the jobs gets them once '
      'they can be read', (tester) async {
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    addTearDown(() => NativeSheetBridge.instance.debugIsIOSOverride = null);
    const channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];
    var presented = false;
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
      channel,
      (message) async {
        patches.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetApplyDetailPatchRequest,
        );
        return <Object?>[presented];
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(channel, null),
    );
    const alerts = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentAlert',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    final told = <String>[];
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
      alerts,
      (message) async {
        final alert = (message! as List<Object?>).single!;
        told.add((alert as PlatformNativeSheetAlertRequest).title);
        return <Object?>['ok'];
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(alerts, null),
    );
    final jobs = _UnreadJobsController();
    final capabilities = Completer<HermesCapabilities>();
    final container = ProviderContainer(
      overrides: [
        hermesJobsProvider.overrideWith(() => jobs),
        hermesCapabilitiesProvider.overrideWith((_) => capabilities.future),
      ],
    );
    addTearDown(container.dispose);
    // Not known yet, the jobs could be switched.
    container.read(hermesCapabilitiesProvider);
    final end = followUnreadNativeJobs(container, l10n: AppLocalizationsEn());
    await tester.pump(const Duration(seconds: 1));
    check(patches).isEmpty();

    jobs.unread = false;
    await tester.pump(const Duration(seconds: 15));
    await tester.pump(const Duration(milliseconds: 10));
    check(patches).isNotEmpty();
    NativeSheetItemKind kind() => NativeSheetItemKind.values.byName(
      patches.last.items.first.kind.name,
    );
    check(kind()).equals(NativeSheetItemKind.toggle);
    capabilities.complete(const HermesCapabilities(jobsAdmin: false));

    // The sheet before it was still closing; the jobs wait for this one.
    patches.clear();
    presented = true;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    check(patches).length.equals(1);
    check(patches.single.items.map((item) => item.title))
        .contains('Daily summary');
    check(kind()).equals(NativeSheetItemKind.info);

    // A switch drawn before the answer is drawn back and told, and nothing is sent.
    await toggleNativeJob(
      container,
      'job-1',
      false,
      l10n: AppLocalizationsEn(),
    );
    check(jobs.changes).equals(0);
    check(patches).length.equals(2);
    check(told).deepEquals([AppLocalizationsEn().hermesJobPauseFailed]);
    end();
    await tester.pump();
  });

  testWidgets('jobs sheet failure logs never include a raw job id', (
    tester,
  ) async {
    const hostileJobId = 'job-configured-api-secret';
    const providerErrorSecret = 'provider-error-reflected-job-id';
    const providerStackSecret = 'provider-stack-reflected-job-id';
    final logs = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };

    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            hermesJobsProvider.overrideWith(
              () => _FailingJobsController(
                jobId: hostileJobId,
                errorSecret: providerErrorSecret,
                stackSecret: providerStackSecret,
              ),
            ),
            hermesCapabilitiesProvider.overrideWith(
              (ref) async => const HermesCapabilities(),
            ),
          ],
          child: const MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            home: Scaffold(
              body: SizedBox(height: 640, child: HermesJobsSheet()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggle = tester.widget<AdaptiveSwitch>(find.byType(AdaptiveSwitch));
      toggle.onChanged!(false);
      await tester.pumpAndSettle();
    } finally {
      debugPrint = previousDebugPrint;
    }

    final combinedLogs = logs.join('\n');
    check(combinedLogs).contains('toggle-failed');
    check(combinedLogs).contains('enabled=false');
    check(combinedLogs).not((value) => value.contains(hostileJobId));
    check(combinedLogs).not((value) => value.contains(providerErrorSecret));
    check(combinedLogs).not((value) => value.contains(providerStackSecret));
  });
}

class _PendingJobsController extends HermesJobsController {
  final runCompleter = Completer<void>();
  int runCalls = 0;
  final List<(String, bool)> toggleCalls = [];

  @override
  Future<List<HermesJob>> build() async => const [
    HermesJob(
      id: 'job-1',
      name: 'Daily summary',
      prompt: 'Summarize updates',
      schedule: '0 9 * * *',
    ),
  ];

  @override
  Future<void> runNow(String id) {
    runCalls++;
    return runCompleter.future;
  }

  @override
  Future<bool> setEnabled(String id, bool enabled) async {
    toggleCalls.add((id, enabled));
    return true;
  }
}

class _UnreadJobsController extends HermesJobsController {
  bool unread = true;

  int builds = 0;
  int changes = 0;

  @override
  Future<bool> setEnabled(String id, bool enabled) async {
    changes++;
    return true;
  }

  @override
  Future<List<HermesJob>> build() {
    builds++;
    return reading(
      () async => unread
          ? throw Exception('unread')
          : const [
              HermesJob(
                id: 'job-1',
                name: 'Daily summary',
                prompt: 'Summarize updates',
                schedule: '0 9 * * *',
              ),
            ],
    );
  }
}

class _ManyJobsController extends HermesJobsController {
  /// The jobs being switched, each until its own is completed.
  final switching = <String, Completer<bool>>{};

  @override
  Future<bool> setEnabled(String id, bool enabled) =>
      (switching[id] = Completer<bool>()).future;

  @override
  Future<List<HermesJob>> build() async => [
    for (var index = 1; index <= 20; index++)
      HermesJob(
        id: 'job-$index',
        name: 'Schedule $index',
        prompt: 'Summarize updates',
        schedule: '0 9 * * *',
      ),
  ];
}

class _FailingJobsController extends HermesJobsController {
  _FailingJobsController({
    required this.jobId,
    required this.errorSecret,
    required this.stackSecret,
  });

  final String jobId;
  final String errorSecret;
  final String stackSecret;

  @override
  Future<List<HermesJob>> build() async => [
    HermesJob(
      id: jobId,
      name: 'Unsafe provider job',
      prompt: 'Never expose my opaque identifier',
      schedule: '0 9 * * *',
    ),
  ];

  @override
  Future<bool> setEnabled(String id, bool enabled) => Future<bool>.error(
    StateError('$errorSecret $id'),
    StackTrace.fromString(stackSecret),
  );
}
