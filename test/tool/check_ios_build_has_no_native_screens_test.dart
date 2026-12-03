import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/check_ios_build_has_no_native_screens.dart';

Uint8List _binary(String text) =>
    Uint8List.fromList([0, 1, 2, ...latin1.encode(text), 0xff]);

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('ios-build-check'));
  tearDown(() => temp.deleteSync(recursive: true));

  test('an App Store build holds none of the markers; one built with native '
      'screens shows each, in the binary that carries it', () {
    final clean = scan({
      executable: _binary('Runner NativeScreenHostApi PushBridge'),
      // The Dart side's name in the executable, or the reverse, is not one.
      dartApp: _binary('ConduitProtocol main.dart'),
    });
    check(clean.where((r) => r.found)).isEmpty();

    final flagged = scan({
      executable: _binary(
        '15ConduitProtocol14HostConnectionC ConduitTheme ConduitStrings '
        'ConduitScreens conduit/protocol/control',
      ),
      dartApp: _binary('conduit/protocol/rpc conduit/protocol/control'),
    });
    check(flagged.every((r) => r.found)).isTrue();
  });

  void writeApp(String path, {bool withDart = true}) {
    Directory('$path/Frameworks/App.framework').createSync(recursive: true);
    File('$path/Runner').writeAsBytesSync(_binary('ConduitProtocol'));
    if (withDart) {
      File('$path/Frameworks/App.framework/App').writeAsBytesSync(_binary(''));
    }
  }

  test('reads a Runner.app, an .xcarchive and an .ipa alike', () {
    writeApp('${temp.path}/Runner.app');
    writeApp('${temp.path}/Runner.xcarchive/Products/Applications/Runner.app');
    final ipa = Archive()
      ..addFile(ArchiveFile.bytes('Payload/Runner.app/Runner', _binary('x')))
      ..addFile(
        ArchiveFile.bytes(
          'Payload/Runner.app/Frameworks/App.framework/App',
          _binary('conduit/protocol/control'),
        ),
      );
    File('${temp.path}/Runner.ipa').writeAsBytesSync(ZipEncoder().encode(ipa));

    // A folder is often given with the slash a shell completes it with.
    for (final build in [
      'Runner.app',
      'Runner.xcarchive',
      'Runner.app/',
      'Runner.xcarchive/',
    ]) {
      final found = scan(readBuild('${temp.path}/$build'));
      check(
        because: build,
        found.where((r) => r.found).map((r) => r.marker),
      ).deepEquals(['ConduitProtocol']);
    }
    final fromIpa = scan(readBuild('${temp.path}/Runner.ipa'));
    check(fromIpa.where((r) => r.found).map((r) => (r.binary, r.marker)))
        .deepEquals([(dartApp, 'conduit/protocol/control')]);
  });

  test('a folder that is not a whole build is refused, not passed', () {
    writeApp('${temp.path}/Runner.app', withDart: false);
    check(() => readBuild('${temp.path}/Runner.app')).throws<FormatException>();
    check(() => readBuild('${temp.path}/Missing.ipa'))
        .throws<FormatException>();
  });
}
