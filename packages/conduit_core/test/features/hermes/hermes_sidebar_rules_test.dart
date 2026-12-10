import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:test/test.dart';

/// The rules the Hermes history's rows follow in every sidebar: the Flutter
/// tab's widgets and the native list both read them.
void main() {
  test('Scheduled Agents shows and says what it says by the shared cases', () {
    final file =
        jsonDecode(
              File(
                'test/fixtures/hermes_schedules_summary.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final cases = (file['cases'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(5);
    for (final testCase in cases) {
      final offered = testCase['offered'] as bool?;
      final jobs = (testCase['jobs'] as List?)?.cast<bool>();
      final summary = hermesSchedulesSummary(
        jobs == null
            ? null
            : [
                for (final (index, enabled) in jobs.indexed)
                  HermesJob(
                    id: 'job-$index',
                    prompt: 'Water the seedlings',
                    schedule: '0 9 * * *',
                    enabled: enabled,
                  ),
              ],
        loading: testCase['loading'] as bool,
        failed: testCase['failed'] as bool,
      );
      check(
        because: testCase['name'] as String,
        (
          hermesJobsOffered(
            offered == null ? null : HermesCapabilities(jobs: offered),
          ),
          summary.kind.name,
          summary.active,
          summary.total,
        ),
      ).equals((
        testCase['shown'] as bool,
        testCase['kind'] as String,
        testCase['active'] as int,
        testCase['total'] as int,
      ));
    }
  });

  test('a room says when it was last active by the shared cases', () async {
    final file =
        jsonDecode(
              File('test/fixtures/hermes_room_activity.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final cases = (file['cases'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(5);
    for (final testCase in cases) {
      check(
        because: testCase['name'] as String,
        hermesRoomActivity(
          DateTime.parse(testCase['at'] as String),
          now: DateTime.parse(testCase['now'] as String),
        ).name,
      ).equals(testCase['kind'] as String);
    }
    await initializeDateFormatting('de');
    final monday = DateTime(2026, 1, 5, 9);
    check(
      formatHermesRoomActivity(
        monday,
        yesterday: 'Gestern',
        locale: 'de',
        now: DateTime(2026, 1, 7, 12),
      ),
    ).equals('Mo');
    check(
      formatHermesRoomActivity(
        DateTime(2026, 1, 6, 9),
        yesterday: 'Gestern',
        locale: 'de',
        now: DateTime(2026, 1, 7, 12),
      ),
    ).equals('Gestern');
  });

  test('a connection is summed up by its kind, host, and plain HTTP by the '
      'shared cases', () {
    final file =
        jsonDecode(
              File(
                'test/fixtures/hermes_connection_summary.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final cases = (file['cases'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(5);
    for (final testCase in cases) {
      final parts = hermesConnectionSummaryParts(
        HermesConnectionProfile(
          id: 'c1',
          name: 'Greenhouse',
          documentTrustPrincipalId: 'p1',
          baseUrl: testCase['baseUrl'] as String,
          mode: testCase['mode'] == 'desktop'
              ? HermesBackendMode.desktopGateway
              : HermesBackendMode.responsesApi,
        ),
      );
      check(
        because: testCase['name'] as String,
        (parts.desktopGateway, parts.host, parts.plainHttp),
      ).equals((
        testCase['desktopGateway'] as bool,
        testCase['host'] as String,
        testCase['plainHttp'] as bool,
      ));
    }
  });
}
