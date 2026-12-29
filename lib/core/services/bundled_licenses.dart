import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/services.dart' show rootBundle;

/// Adds to the licence page what the app ships outside its packages, or inside
/// one whose own licence names it without its text.
void registerBundledLicenses() {
  for (final (packages, asset, before) in const [
    (['noVNC', 'pako'], 'assets/computer/novnc-LICENSE.txt', ''),
    // In flutter_tex, and the parts of its font beside it.
    (['MathJax'], 'assets/mathjax_font/LICENSE', ''),
    // The inbuilt Tailscale library's Go modules (native/tailscale/notices.sh).
    (
      ['Inbuilt Tailscale (Go modules)'],
      'native/tailscale/THIRD_PARTY_NOTICES.md',
      '',
    ),
    // In mermaid_core.
    (
      ['dart_dagre'],
      'third_party/mermaid/packages/mermaid_core/lib/src/vendor/dagre/LICENSE',
      '',
    ),
    (
      ['KaTeX fonts'],
      'third_party/katex/packages/katex/fonts/OFL.txt',
      'Copyright (c) 2009-2010, Design Science, Inc. (<www.mathjax.org>)\n\n'
          'Copyright (c) 2014-2018 Khan Academy (<www.khanacademy.org>)\n\n',
    ),
  ]) {
    LicenseRegistry.addLicense(() async* {
      yield LicenseEntryWithLineBreaks(
        packages,
        before + await rootBundle.loadString(asset),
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
