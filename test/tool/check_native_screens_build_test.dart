import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

/// Runs the Runner's "Check Native Screens" phase with the build settings
/// Xcode would give it; returns its exit code.
int _phase({
  required String configuration,
  List<String> defines = const [],
  String? xcodeSide,
}) {
  final result = Process.runSync(
    'sh',
    ['tool/check_native_screens_build.sh'],
    environment: {
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'CONFIGURATION': configuration,
      'DART_DEFINES': defines
          .map((d) => base64.encode(utf8.encode(d)))
          .join(','),
      'CONDUIT_NATIVE_SCREENS': ?xcodeSide,
    },
    includeParentEnvironment: false,
  );
  return result.exitCode;
}

void main() {
  const define = 'CONDUIT_NATIVE_SCREENS=true';
  const relay = 'CONDUIT_PUSH_RELAY_URL=https://relay.example.test';

  test('a debug build passes with the define or without it', () {
    check(_phase(configuration: 'Debug', xcodeSide: 'YES')).equals(0);
    check(
      _phase(
        configuration: 'Debug',
        defines: [relay, define],
        xcodeSide: 'YES',
      ),
    ).equals(0);
  });

  test('a release or profile build takes both sides or neither', () {
    for (final configuration in ['Release', 'Profile']) {
      check(
        because: '$configuration as today',
        _phase(configuration: configuration, defines: [relay], xcodeSide: 'NO'),
      ).equals(0);
      check(
        because: '$configuration for TestFlight',
        _phase(
          configuration: configuration,
          defines: [relay, define],
          xcodeSide: 'YES',
        ),
      ).equals(0);
      check(
        because: '$configuration with the define alone',
        _phase(
          configuration: configuration,
          defines: [define],
          xcodeSide: 'NO',
        ),
      ).equals(1);
      check(
        because: '$configuration with the xcconfig alone',
        _phase(
          configuration: configuration,
          defines: [relay],
          xcodeSide: 'YES',
        ),
      ).equals(1);
    }
  });

  test('only the define set to true counts', () {
    check(
      _phase(
        configuration: 'Release',
        defines: ['CONDUIT_NATIVE_SCREENS=false'],
        xcodeSide: 'NO',
      ),
    ).equals(0);
    check(_phase(configuration: 'Release')).equals(0);
  });

  test('a define given twice counts as its last value, as Dart takes it', () {
    const off = 'CONDUIT_NATIVE_SCREENS=false';
    check(
      because: 'true then false is off',
      _phase(configuration: 'Release', defines: [define, off], xcodeSide: 'NO'),
    ).equals(0);
    check(
      because: 'true then false with the xcconfig is a mismatch',
      _phase(
        configuration: 'Release',
        defines: [define, off],
        xcodeSide: 'YES',
      ),
    ).equals(1);
    check(
      because: 'false then true is on',
      _phase(
        configuration: 'Release',
        defines: [off, define],
        xcodeSide: 'YES',
      ),
    ).equals(0);
  });
}
