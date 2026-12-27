import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/direct_connections/services/apple_pcc_host.dart';

/// Why an Apple model can't be used, in the app's language. The bridge
/// (`ios/Runner/PccBridge.swift`) says it in English, which the core also puts
/// in an answer's error: its sentences are recognized here, and a sentence of
/// no reason, or a new one, reads as the plain "not available".
String appleUnavailableText(
  AppLocalizations l10n,
  PlatformPccStatus status, {
  required bool onDevice,
}) => switch (status.message) {
  'Apple On-Device requires iOS 26 and an Apple Intelligence device.' =>
    l10n.appleOnDeviceNeedsNewerIos,
  'This device does not support Apple Intelligence.' =>
    l10n.appleIntelligenceUnsupported,
  'Turn on Apple Intelligence to use Apple On-Device.' =>
    l10n.appleIntelligenceOff,
  'The Apple on-device model is still downloading or not ready.' =>
    l10n.appleOnDeviceNotReady,
  'Apple Private Cloud Compute requires iOS 27 and an eligible device.' =>
    l10n.applePccNeedsNewerIos,
  'Apple Private Cloud Compute is not enabled in this build of Conduit.' =>
    l10n.applePccNotInBuild,
  'Apple Private Cloud Compute is not ready on this device.' =>
    l10n.applePccNotReady,
  'The Apple Private Cloud Compute daily usage limit has been reached.' =>
    l10n.applePccQuotaReached,
  _ => onDevice ? l10n.appleOnDeviceUnavailable : l10n.applePccUnavailable,
};
