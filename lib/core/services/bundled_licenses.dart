import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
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
  // One for each section.
  LicenseRegistry.addLicense(() async* {
    final notices = await rootBundle.loadString('THIRD_PARTY_NOTICES.md');
    for (final section in notices.split('\n## ').skip(1)) {
      final end = section.indexOf('\n');
      yield LicenseEntryWithLineBreaks([
        section.substring(0, end).trim(),
      ], section.substring(end).trim());
    }
  });
}
