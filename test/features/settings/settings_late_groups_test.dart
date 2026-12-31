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
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:riverpod/riverpod.dart';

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
