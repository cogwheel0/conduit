// Refuses an iOS build that holds native-screen code, so a build made with
// CONDUIT_NATIVE_SCREENS (for TestFlight) never goes to App Store review.
//
//   dart run tool/check_ios_build_has_no_native_screens.dart <build>
//
// <build> is a `Runner.app`, an `.ipa`, or an `.xcarchive`. It looks in the
// app's executable and in Flutter's `App.framework/App` for names only the
// native-screen code carries, and lists each one it looks for and whether it
// found it, so a build made with the flag shows which of them a real build
// keeps.
//
// Exit codes: 0 none found, 1 found, 2 not a build it can read.
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// The app's executable, by the name its bundle gives it.
const String executable = 'executable';

/// Flutter's compiled Dart.
const String dartApp = 'App.framework/App';

/// What only the native-screen code puts in a binary.
const List<({String binary, String marker, String source})> markers = [
  (
    binary: executable,
    marker: 'ConduitProtocol',
    source: 'the ios/ConduitProtocol package',
  ),
  (
    binary: executable,
    marker: 'ConduitTheme',
    source: 'the ios/ConduitTheme package',
  ),
  (
    binary: executable,
    marker: 'ConduitStrings',
    source: 'the ios/ConduitStrings package',
  ),
  (
    binary: executable,
    marker: 'ConduitScreens',
    source: 'the ios/ConduitScreens package',
  ),
  (
    binary: executable,
    marker: 'conduit/protocol/control',
    source: 'ios/Runner/FlutterHostChannel.swift',
  ),
  (
    binary: dartApp,
    marker: 'conduit/protocol/control',
    source: 'lib/platform/protocol_channel_host.dart',
  ),
];

/// A build's binaries, keyed [executable] and [dartApp].
typedef BuildBinaries = Map<String, Uint8List>;

/// Each of [markers], and whether its binary holds it.
List<({String binary, String marker, String source, bool found})> scan(
  BuildBinaries binaries,
) => [
  for (final m in markers)
    (
      binary: m.binary,
      marker: m.marker,
      source: m.source,
      found: _contains(binaries[m.binary]!, m.marker.codeUnits),
    ),
];

bool _contains(Uint8List haystack, List<int> needle) {
  final first = needle.first;
  final last = haystack.length - needle.length;
  outer:
  for (var i = 0; i <= last; i++) {
    if (haystack[i] != first) continue;
    for (var j = 1; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}

/// Reads the two binaries of the build at [path], or throws a
/// [FormatException] saying what is missing.
BuildBinaries readBuild(String build) {
  // A folder may be given with the slash a shell completes it with.
  final path = build.replaceFirst(RegExp(r'/+$'), '');
  if (path.endsWith('.ipa')) return _readIpa(File(path));
  final directory = Directory(path);
  if (!directory.existsSync()) {
    throw FormatException('no build at $path');
  }
  if (path.endsWith('.xcarchive')) {
    final applications = Directory('$path/Products/Applications');
    final apps = applications.existsSync()
        ? applications
              .listSync()
              .whereType<Directory>()
              .where((d) => d.path.endsWith('.app'))
              .toList()
        : const <Directory>[];
    if (apps.length != 1) {
      throw FormatException('expected one app in ${applications.path}');
    }
    return _readApp(apps.single);
  }
  return _readApp(directory);
}

BuildBinaries _readApp(Directory app) {
  File file(String relative) {
    final file = File('${app.path}/$relative');
    if (!file.existsSync()) {
      throw FormatException('no $relative in ${app.path}');
    }
    return file;
  }

  return {
    executable: file(_bundleName(app.path)).readAsBytesSync(),
    dartApp: file('Frameworks/$dartApp').readAsBytesSync(),
  };
}

BuildBinaries _readIpa(File ipa) {
  if (!ipa.existsSync()) throw FormatException('no build at ${ipa.path}');
  final archive = ZipDecoder().decodeBytes(ipa.readAsBytesSync());
  final appPrefix = RegExp(r'^Payload/([^/]+\.app)/');
  final apps = archive.files
      .map((f) => appPrefix.firstMatch(f.name)?.group(1))
      .nonNulls
      .toSet();
  if (apps.length != 1) {
    throw FormatException('expected one app under Payload/ in ${ipa.path}');
  }
  final root = 'Payload/${apps.single}';
  Uint8List entry(String relative) {
    final file = archive.findFile('$root/$relative');
    if (file == null) throw FormatException('no $relative in ${ipa.path}');
    return file.content;
  }

  return {
    executable: entry(_bundleName(apps.single)),
    dartApp: entry('Frameworks/$dartApp'),
  };
}

/// `Runner` for `…/Runner.app`: Flutter names the executable after it.
String _bundleName(String appPath) {
  final base = appPath.split('/').lastWhere((part) => part.isNotEmpty);
  return base.substring(0, base.length - '.app'.length);
}

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln(
      'usage: dart run tool/check_ios_build_has_no_native_screens.dart '
      '<Runner.app | .ipa | .xcarchive>',
    );
    exit(2);
  }
  final BuildBinaries binaries;
  try {
    binaries = readBuild(args.single);
  } on FormatException catch (error) {
    stderr.writeln('Cannot read the build: ${error.message}');
    exit(2);
  }
  final results = scan(binaries);
  for (final r in results) {
    final where = r.binary == executable ? 'the app executable' : r.binary;
    stdout.writeln(
      '${r.found ? 'FOUND ' : 'absent'} "${r.marker}" in $where '
      '(${r.source})',
    );
  }
  if (results.any((r) => r.found)) {
    stderr.writeln(
      'This build holds native-screen code: it was made with '
      'CONDUIT_NATIVE_SCREENS, for TestFlight only. Build the App Store '
      'one without it (docs/BUILDING.md).',
    );
    exit(1);
  }
  stdout.writeln('No native-screen code: fit for the App Store.');
}
