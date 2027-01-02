import 'dart:io' show Platform;

import 'package:riverpod/riverpod.dart';

import '../../../auth/openwebui_web_sign_in.dart'
    show WebViewHost, webViewHostOf;
import 'hermes_providers.dart' show hermesConfigProvider;

/// Whether the Hermes in use runs on this device, so that an address of its own
/// computer opens here. Never on a phone or a tablet.
final hermesIsHereProvider = Provider<bool>(
  (ref) => hermesIsHere(
    ref.watch(hermesConfigProvider.select((config) => config.baseUrl)),
    onComputer: runsOnComputer,
  ),
);

/// Whether the core runs on a computer, not on a phone or a tablet.
final bool runsOnComputer =
    Platform.isMacOS || Platform.isWindows || Platform.isLinux;

/// By its saved [address], which is then this computer's own. A tunnel to another
/// one looks the same: what a press opens then is an address here that nothing
/// answers, or a program of the user's.
bool hermesIsHere(String address, {required bool onComputer}) {
  if (!onComputer) return false;
  final uri = Uri.tryParse(address.trim());
  return uri != null && webViewHostOf(uri) == WebViewHost.thisDevice;
}
