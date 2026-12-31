import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:test/test.dart';

/// The page the Mac tries in a real web view (`--fixture artifact-page`) is the
/// core's. Its script and its server are put in there, and its word, which is
/// another in each page, is all noughts.
void main() {
  Map<String, dynamic> fixture(String name) =>
      jsonDecode(File('test/fixtures/$name').readAsStringSync())
          as Map<String, dynamic>;

  test('the page the Mac tries is the one it shows', () {
    final tried = fixture('artifacts/page.json');
    final names = fixture('mcp_apps/desktop_page.json');
    final folder = Uri.parse('http://artifact.example:4711/files/');
    final page = ArtifactPage(
      document: artifactHostPage(
        '<!doctype html><body><p>Tide table</p><script>__SCRIPT__</script>',
        title: 'Tide table',
        folder: folder,
        closed: false,
        policies: const [],
        state: const {},
        dark: false,
        language: 'en',
        refusal: 'refusal',
        asksForFiles: false,
        missingFiles: 'missingFiles',
        left: 'left',
        restless: 'restless',
        notSaved: 'notSaved',
        bridge: ArtifactBridge(
          toHost: names['bridge'] as String,
          deliverName: names['deliverName'] as String,
        ),
      ).replaceAll(RegExp(r'\b[0-9a-f]{32}\b'), '0' * 32),
      baseUrl: webEmbedBaseUrl('$folder'),
      hosts: const [],
      anySite: true,
      loadsOtherSites: false,
      webAddress: folder,
    );
    final made = {
      'html': page.document,
      'baseUrl': page.baseUrl,
      'frameScripts': page.frameScripts,
    };
    check(
      because: jsonEncode(made),
      {...tried}..remove('about'),
    ).deepEquals(made);
  });
}
