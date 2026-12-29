import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/native_licenses.dart';

void main() {
  String read(String path) => File(path).readAsStringSync();

  test('each Swift package of the app is in the notices at its version', () {
    final resolved = read(packageResolved);
    List<String> differences(String resolved) => iosDifferences(
      resolved,
      shared: read(sharedNotices),
      own: read(iosNotices),
    );
    check(differences(resolved)).isEmpty();
    check(differences(resolved.replaceFirst('cryptoswift', 'newswift'))).length
        .equals(2);
  });

  test("Gradle's list is read at the versions it settled on, and a library "
      'without a text, or a text without one, is named', () {
    const list = r'''
releaseRuntimeClasspath - Resolved configuration for runtime for variant: release
+--- com.example:kept:1.0
|    +--- com.example:raised:1.0 -> 2.0 (*)
|    +--- com.example:bound:{strictly 3.1} -> 3.1
|    +--- com.example:only-a-constraint:9.0 (c)
|    \--- com.example:old:1.0 -> com.example:other:4.0
+--- project :a_plugin
\--- io.flutter:flutter_embedding_release:1.0.0-abc
''';
    final built = gradleLibraries(list);
    check(built.map((l) => '${l.name} ${l.version}')).unorderedEquals([
      'com.example:kept 1.0',
      'com.example:raised 2.0',
      'com.example:bound 3.1',
      'com.example:other 4.0',
    ]);
    const shared =
        '# Notices\n\n## Kept\n\n- com.example:kept 1.0\n- kept 1.0\n\nText';
    const own =
        '# Notices\n\n## Bound\n\n- com.example:bound 3.0\n'
        '- com.example:raised 2.0\n\nText\n- com.example:other 4.0\n';
    check(androidDifferences(built, shared: shared, own: own)).deepEquals([
      'com.example:bound 3.0 is in the notices, but not in the app.',
      'com.example:bound 3.1 is in the app, but not in its notices.',
      'com.example:other 4.0 is in the app, but not in its notices.',
    ]);
  });

  test("the foss build's notices name none of Google's services", () {
    for (final path in [androidNotices('foss'), sharedNotices]) {
      check(
        because: path,
        RegExp(
          r'com\.google\.(firebase|android\.gms|mlkit)|Play services|ML Kit',
        ).hasMatch(read(path)),
      ).isFalse();
    }
    check(read(androidNotices('play'))).contains('com.google.mlkit:common');
  });
}
