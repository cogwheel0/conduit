import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart'
    show
        LicenseEntry,
        LicenseEntryWithLineBreaks,
        LicenseRegistry,
        TargetPlatform,
        defaultTargetPlatform;
import 'package:flutter/services.dart' show rootBundle;

/// Adds to the licence page what the app ships outside its packages, or inside
/// one whose own licence names it without its text.
void registerBundledLicenses() {
  for (final (packages, asset) in const [
    (['noVNC', 'pako'], 'assets/computer/novnc-LICENSE.txt'),
    // In flutter_tex, and the parts of its font beside it.
    (['MathJax'], 'assets/mathjax_font/LICENSE'),
    // The inbuilt Tailscale library's Go modules (native/tailscale/notices.sh).
    (
      ['Inbuilt Tailscale (Go modules)'],
      'native/tailscale/THIRD_PARTY_NOTICES.md',
    ),
    // In mermaid_core.
    (
      ['dart_dagre'],
      'third_party/mermaid/packages/mermaid_core/lib/src/vendor/dagre/LICENSE',
    ),
  ]) {
    LicenseRegistry.addLicense(() async* {
      yield LicenseEntryWithLineBreaks(
        packages,
        await rootBundle.loadString(asset),
      );
    });
  }
  for (final asset in [
    'THIRD_PARTY_NOTICES.md',
    // The native libraries (tool/native_licenses.dart).
    'native/THIRD_PARTY_NOTICES.md',
    ...switch (defaultTargetPlatform) {
      TargetPlatform.iOS => const ['ios/THIRD_PARTY_NOTICES.md'],
      // Gradle adds the play or the foss build's.
      TargetPlatform.android => const ['android/licenses.md'],
      _ => const <String>[],
    },
  ]) {
    LicenseRegistry.addLicense(() => _sections(asset));
  }
}

/// An entry for each section of [asset]. Its title names what it is for.
Stream<LicenseEntry> _sections(String asset) async* {
  final String notices;
  try {
    notices = await rootBundle.loadString(asset);
  } catch (error) {
    // One file missing leaves the page the others.
    DebugLogger.error('licenses-missing', scope: 'app/licenses', error: error);
    return;
  }
  for (final section in notices.split('\n## ').skip(1)) {
    final end = section.indexOf('\n');
    yield LicenseEntryWithLineBreaks(
      section.substring(0, end).trim().split(', '),
      section.substring(end).trim(),
    );
  }
}
