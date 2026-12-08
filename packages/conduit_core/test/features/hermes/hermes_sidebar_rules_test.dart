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
  group('Scheduled Agents', () {
    HermesJob job(String id, {bool enabled = true}) =>
        HermesJob(id: id, prompt: 'Water the seedlings', schedule: '0 9 * * *', enabled: enabled);

    test('show unless the server says it has none', () {
      check(hermesJobsOffered(null)).isTrue();
      check(hermesJobsOffered(const HermesCapabilities())).isTrue();
      check(
        hermesJobsOffered(const HermesCapabilities(jobs: false)),
      ).isFalse();
    });

    test('say what is loading, unavailable, none, or how many are on', () {
      check(
        hermesSchedulesSummary(null, loading: true, failed: false).kind,
      ).equals(HermesSchedulesSummaryKind.loading);
      check(
        hermesSchedulesSummary(null, loading: false, failed: true).kind,
      ).equals(HermesSchedulesSummaryKind.unavailable);
      check(
        hermesSchedulesSummary(const [], loading: false, failed: false).kind,
      ).equals(HermesSchedulesSummaryKind.none);
      final counted = hermesSchedulesSummary(
        [job('a'), job('b', enabled: false), job('c')],
        loading: true,
        failed: false,
      );
      check(counted.kind).equals(HermesSchedulesSummaryKind.active);
      check(counted.active).equals(2);
      check(counted.total).equals(3);
    });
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
      formatHermesRoomActivity(monday, locale: 'de', now: DateTime(2026, 1, 7, 12)),
    ).equals('Mo');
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
