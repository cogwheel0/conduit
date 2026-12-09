import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot_face.dart';
import 'package:test/test.dart';

void main() {
  test('a bot face is drawn by the shared cases', () {
    final file =
        jsonDecode(
              File('test/fixtures/hermes_bot_faces.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final cases = (file['cases'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(20);
    for (final testCase in cases) {
      final rgb = hermesBotFaceColor(testCase['color'] as String);
      check(because: testCase['name'] as String, (
        hermesBotFace(testCase['shape'] as String).name,
        rgb.toRadixString(16).padLeft(6, '0'),
        hermesBotFaceIsDark(rgb),
      )).equals((
        testCase['face'] as String,
        testCase['rgb'] as String,
        testCase['dark'] as bool,
      ));
    }
  });

  test('a room member that is no bot of the roster keeps one colour', () {
    final file =
        jsonDecode(
              File('test/fixtures/hermes_bot_faces.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final cases = (file['members'] as List).cast<Map<String, dynamic>>();
    check(cases.length).isGreaterThan(6);
    for (final testCase in cases) {
      check(
        because: testCase['name'] as String,
        hermesRoomMemberFaceColor(
          testCase['profile'] as String,
        ).toRadixString(16).padLeft(6, '0'),
      ).equals(testCase['rgb'] as String);
    }
  });
}
