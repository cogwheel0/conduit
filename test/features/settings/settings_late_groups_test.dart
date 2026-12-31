import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/direct_connection_settings_page_builders.dart';
import 'package:conduit/features/settings/pages/hermes_job_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_page_ids.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/pages/scheduled_task_settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show reviewerModeProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:riverpod/riverpod.dart';

import '../../support/fake_time.dart';
import '../automations/automation_harness.dart';

final _l10n = AppLocalizationsEn();

/// The page's headings and rows, from the top.
List<String> _rows(NativeSheetDetailConfig page) => [
  for (final item in page.items) item.id,
  for (final section in page.sections) ...[
    'heading ${section.title}',
    for (final item in section.items) item.id,
  ],
];

/// [rows], there while a page waits ([before]), are where they were once the
/// late rows came ([after]).
void _staysPut(
  NativeSheetDetailConfig before,
  NativeSheetDetailConfig after, {
  required List<String> rows,
}) {
  final (waiting, come) = (_rows(before), _rows(after));
  check(come.length).isGreaterThan(waiting.length);
  for (final row in rows) {
    check(because: '$row is there while the page waits', waiting).contains(row);
    check(
      because: '$row moved',
      come.indexOf(row),
    ).equals(waiting.indexOf(row));
  }
}

/// A connection kept on this device.
final class _Shed extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => [
    DirectConnectionProfile(
      id: 'local',
      name: 'Shed',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://shed.example/v1',
    ),
  ];
}

/// Says after four seconds which models it has, none with a context limit.
final class _SlowModels extends Fake implements DirectProviderAdapter {
  @override
  String get key => kOpenAiCompatibleAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(DirectConnectionProfile profile) =>
      Future.delayed(
        const Duration(seconds: 4),
        () => [
          for (final id in ['reef', 'cove']) DirectRemoteModel(id: id),
        ],
      );
}

/// A group that comes after its page stands below what was there at once, so
/// it pushes nothing down.
void main() {
  setUpAll(initializeDateFormatting);

  test("a Hermes connection's toolsets leave the gateway's rows in place", () {
    NativeSheetDetailConfig page({List<HermesToolset>? toolsets}) =>
        buildHermesServerPage(
          _l10n,
          'garden',
          HermesManagementState(
            capabilities: const HermesCapabilities(),
            desktop: true,
            toolsets: toolsets,
            status: toolsets == null ? null : const {'version': '0.23.0'},
          ),
        );
    _staysPut(
      page(),
      page(
        toolsets: const [
          HermesToolset(name: 'web', label: 'Web'),
          HermesToolset(name: 'files', label: 'Files'),
          HermesToolset(name: 'shell', label: 'Shell'),
        ],
      ),
      rows: [
        hermesConnectionRowId('reload-skills', 'garden'),
        hermesConnectionRowId('sign-out', 'garden'),
      ],
    );
  });

  test("the server's own connections leave the device's rows in place", () {
    final device = DirectConnectionProfile(
      id: 'local',
      name: 'Shed',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://shed.example/v1',
    );
    NativeSheetDetailConfig page(
      AsyncValue<OpenWebUiDirectConnectionsSnapshot?> server,
    ) => buildDirectConnectionsPage(
      _l10n,
      DirectSettingsView(
        profiles: AsyncData([device]),
        openWebUi: server,
        showOpenWebUi: true,
        showHistorySync: true,
      ),
    );
    _staysPut(
      page(const AsyncLoading()),
      page(AsyncError(StateError('not reached'), StackTrace.empty)),
      rows: [
        directConnectionPageId(DirectConnectionEditorSource.local, 'local'),
        directRowId('images'),
        directRowId('web-region'),
      ],
    );
  });

  for (final (whose, known) in [
    ('a connection that was never reached', false),
    ('one whose models are known from the run before', true),
  ]) {
    fakeTimeTest(
      'the models without a context limit of $whose leave the rest in '
      'place',
      () async {
        final kept = <String>[];
        Future<ProviderContainer> run() async {
          final container = ProviderContainer(
            retry: (_, _) => null,
            overrides: [
              reviewerModeProvider.overrideWithValue(false),
              openWebUiDirectConnectionsAvailableProvider.overrideWithValue(
                false,
              ),
              directConnectionProfilesProvider.overrideWith(_Shed.new),
              directMcpServersProvider.overrideWithBuild(
                (ref, _) async => const [],
              ),
              directDeviceTrustKeyProvider.overrideWith(
                (ref) async => List.filled(32, 7),
              ),
              directProviderAdapterRegistryProvider.overrideWithValue(
                DirectProviderAdapterRegistry([_SlowModels()]),
              ),
              directModelCacheStoreProvider.overrideWithValue(
                DirectModelCacheStore(
                  read: () async => kept.lastOrNull,
                  write: (value) async => kept.add(value),
                  delete: () async => kept.clear(),
                ),
              ),
            ],
          );
          addTearDown(container.dispose);
          container
            ..listen(directConnectionProfilesProvider, (_, _) {})
            ..listen(directMcpServersProvider, (_, _) {})
            ..listen(directModelDiscoveryProvider, (_, _) {});
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return container;
        }

        NativeSheetDetailConfig page(ProviderContainer container) =>
            buildDirectConnectionsPage(
              _l10n,
              DirectSettingsView.read(container.read),
            );
        bool lists(NativeSheetDetailConfig page) =>
            _rows(page)
                .contains('heading ${_l10n.directContextCompactionTitle}');

        if (known) {
          await run();
          await Future<void>.delayed(const Duration(seconds: 5));
          check(kept).isNotEmpty();
        }
        final container = await run();
        final waiting = page(container);
        check(lists(waiting)).equals(known);
        await Future<void>.delayed(const Duration(seconds: 5));
        final come = page(container);
        check(lists(come)).isTrue();
        if (known) {
          check(_rows(come)).deepEquals(_rows(waiting));
          return;
        }
        _staysPut(
          waiting,
          come,
          rows: [
            directConnectionPageId(DirectConnectionEditorSource.local, 'local'),
            directRowId('images'),
            directRowId('web-region'),
          ],
        );
      },
    );
  }

  test("a Hermes job's runs leave Delete in place", () {
    NativeSheetDetailConfig page(List<HermesSessionSummary>? runs) =>
        buildHermesJobPage(
          _l10n,
          const HermesJobsState(
            desktop: true,
            jobs: [
              HermesJob(
                id: 'job-1',
                name: 'Morning digest',
                prompt: 'Summarize the garden notes',
                schedule: '0 8 * * *',
              ),
            ],
          ),
          'job-1',
          runs: runs,
        );
    final delete = _rows(page(null))
        .singleWhere((row) => row.contains('delete'));
    _staysPut(
      page(null),
      page(const [
        HermesSessionSummary(id: 'run-1', title: 'Monday'),
        HermesSessionSummary(id: 'run-2', title: 'Tuesday'),
      ]),
      rows: [delete],
    );
  });

  testWidgets("a scheduled task's runs leave Delete in place", (tester) async {
    final session = await pumpAutomations(
      tester,
      configureWire: (wire) =>
          wire.runs['a'] = [for (var i = 0; i < 53; i++) runJson('r$i')],
    );
    final id = scheduledTaskPageId('a');
    await session.open(id);
    final before = session.page(id);

    // More of them come.
    await session.change(scheduledTaskRowId('runs-more', 'a'));

    _staysPut(
      before,
      session.page(id),
      rows: [scheduledTaskRowId('delete', 'a')],
    );
  });
}
