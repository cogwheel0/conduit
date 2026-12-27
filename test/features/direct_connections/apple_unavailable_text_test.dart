import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/direct_connections/widgets/apple_unavailable_text.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/direct_connections/services/apple_pcc_host.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// The bridge's statuses, read from its source: a sentence changed there
/// would show in English again.
void main() {
  final l10n = lookupAppLocalizations(const Locale('de'));
  String say(String? message, {required bool onDevice}) => appleUnavailableText(
    l10n,
    PlatformPccStatus(
      availability: PlatformPccAvailability.unavailable,
      quotaStatus: PlatformPccQuotaStatus.unknown,
      quotaLimitReached: false,
      canIncreaseQuota: false,
      message: message,
    ),
    onDevice: onDevice,
  );

  test('each reason the bridge gives has words of its own', () {
    final bridge = File('ios/Runner/PccBridge.swift').readAsStringSync();
    for (final (sentence, onDevice, expected) in [
      (
        'Apple On-Device requires iOS 26 and an Apple Intelligence device.',
        true,
        l10n.appleOnDeviceNeedsNewerIos,
      ),
      (
        'This device does not support Apple Intelligence.',
        true,
        l10n.appleIntelligenceUnsupported,
      ),
      (
        'Turn on Apple Intelligence to use Apple On-Device.',
        true,
        l10n.appleIntelligenceOff,
      ),
      (
        'The Apple on-device model is still downloading or not ready.',
        true,
        l10n.appleOnDeviceNotReady,
      ),
      (
        'Apple Private Cloud Compute requires iOS 27 and an eligible device.',
        false,
        l10n.applePccNeedsNewerIos,
      ),
      (
        'Apple Private Cloud Compute is not enabled in this build of Conduit.',
        false,
        l10n.applePccNotInBuild,
      ),
      (
        'Apple Private Cloud Compute is not ready on this device.',
        false,
        l10n.applePccNotReady,
      ),
      (
        'The Apple Private Cloud Compute daily usage limit has been reached.',
        false,
        l10n.applePccQuotaReached,
      ),
    ]) {
      check(because: sentence, bridge).contains('"$sentence"');
      check(say(sentence, onDevice: onDevice)).equals(expected);
    }
  });

  test('any other sentence reads as not available', () {
    for (final message in [null, 'Apple On-Device is unavailable.']) {
      check(say(message, onDevice: true)).equals(l10n.appleOnDeviceUnavailable);
      check(say(message, onDevice: false)).equals(l10n.applePccUnavailable);
    }
  });
}
