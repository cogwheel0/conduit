import 'package:checks/checks.dart';
import 'package:conduit/core/services/bundled_licenses.dart';
import 'package:flutter/foundation.dart' show LicenseRegistry;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the licence page has the text of each thing bundled by hand', () async {
    LicenseRegistry.reset();
    addTearDown(LicenseRegistry.reset);
    registerBundledLicenses();
    final texts = {
      await for (final entry in LicenseRegistry.licenses)
        for (final package in entry.packages)
          package: entry.paragraphs.map((part) => part.text).join(' '),
    };
    for (final (package, says) in [
      ('noVNC', 'noVNC'),
      ('pako', 'pako'),
      ('MathJax', 'Apache License'),
      ('Inbuilt Tailscale (Go modules)', 'Tailscale'),
      ('dart_dagre', 'Apache License'),
      ('KaTeX fonts', 'Khan Academy'),
      ('KaTeX fonts', 'SIL OPEN FONT LICENSE'),
      // The license itself, not only what names it.
      ('KaTeX fonts', 'PERMISSION & CONDITIONS'),
      ('KaTeX fonts', 'TERMINATION'),
      ('Open WebUI icon', 'Timothy Jaeryang Baek'),
      ('ddgs', 'kamranxdev'),
      ('models.dev logos', 'models.dev'),
      ('Chart.js', 'Chart.js Contributors'),
      ('mermaid.js', 'Knut Sveidqvist'),
      ('Silero VAD', 'Silero Team'),
      ('WebRTC', 'The WebRTC project authors'),
      ('PDFium', 'PDFium Authors'),
      ('ONNX Runtime', 'Microsoft Corporation'),
    ]) {
      check(because: package, texts[package]).isNotNull().contains(says);
    }
    // Each on its own.
    check(texts['ddgs']!).not((it) => it.contains('Chart.js'));
  });
}
