/// The page a web view loads for an artifact ([MadeArtifact]): a host page of
/// Conduit's with the server's page in a frame, as Open WebUI's web client
/// shows one (`ArtifactFrame.svelte`).
///
/// A trust boundary: a model wrote the page. Its frame is sandboxed without
/// `allow-same-origin`, and what it may load is what Open WebUI lets it
/// (`utils/artifacts.py`): anything from any site, unless it may call tools. A
/// page with tools could hand on what they gave it, so it loads from the
/// artifact's own folder and nowhere else ([ArtifactPage.anySite]).
///
/// The page is in the frame as text, not by its address, so that it keeps to the
/// policy of the page around it: forms are sent nowhere. The host runs
/// `webEmbedBlockedLinksScript` in every frame, and for a page held to its own
/// files also the others a [WebEmbedNetwork.blocked] page needs
/// (`web_embed_document.dart`), with the web view held to [ArtifactPage.hosts].
///
/// What the page has, its own files included, it can hand on to another site,
/// as it can in the web client.
library;

import 'dart:convert';

import 'package:meta/meta.dart';

import '../web_embed/html_file_page.dart' show htmlPageLoadsOtherSites;
import '../web_embed/html_tags.dart' show leadingDoctype;
import '../web_embed/page_scripts.dart';
import '../web_embed/web_embed_document.dart'
    show escapeHtmlAttribute, jsonForInlineScript, webEmbedBaseUrl;

/// The longest page shown.
const int kArtifactPageMaxLength = 5 * 1024 * 1024;

/// An artifact's page as a web view shows it.
@immutable
final class ArtifactPage {
  const ArtifactPage({
    required this.document,
    required this.baseUrl,
    required this.hosts,
    this.anySite = false,
    required this.loadsOtherSites,
    required this.webAddress,
  });

  /// The whole page. It holds the address the server gave for this opening:
  /// it is shown, and never stored, logged or shared.
  final String document;

  /// The address to load [document] at.
  final String baseUrl;

  /// What the page may reach, for the web view's own rules: all it needs, or
  /// with [anySite] only where its own files are.
  final List<String> hosts;

  /// The page may load from any site.
  final bool anySite;

  /// The page asks for files that are not its own, on other sites or elsewhere on
  /// the server, and does not get them, on the web neither: parts of it may be
  /// missing. Never with [anySite].
  final bool loadsOtherSites;

  /// The artifact in Open WebUI's web client, which asks for a sign-in: the one
  /// address to open elsewhere or to share.
  final Uri webAddress;

  @override
  String toString() => 'ArtifactPage()';
}

/// The host page for the server's page [html], named [title], whose files are
/// under [folder]. The [policies] it came with hold it here too, whoever set
/// them, and one that is [closed] is held to its own files besides.
///
/// It answers the script the server puts into every page (`artifact_page.js`):
/// the page gets [state], what it saved, and the look. It cannot save or use
/// tools here; it is told so, and [noChanges] says it to the user, once.
String artifactHostPage(
  String html, {
  required String title,
  required Uri folder,
  required bool closed,
  required List<String> policies,
  required Map<String, dynamic> state,
  required bool dark,
  required String language,
  required String noChanges,
}) {
  // Not the page's own folder: a browser prints a policy in its console, and
  // the page's address is not to stand there. The server's policy is as wide.
  final files = _policyAddress(folder.resolve('../'));
  final around = closed
      ? [
          "default-src 'none'; "
              "script-src 'unsafe-inline' 'unsafe-eval' blob: $files; "
              "style-src 'unsafe-inline' $files; "
              'img-src data: blob: $files; media-src data: blob: $files; '
              'font-src data: $files; connect-src data: blob: $files; '
              'worker-src blob:; frame-src about:; child-src about: blob:; '
              "base-uri $files; form-action 'none'",
          pageScriptPolicy(hosts: ["'unsafe-eval'", 'blob:', files]),
        ]
      : ["form-action 'none'"];
  final served = [for (final header in policies) ...header.split(',')];
  final start = leadingDoctype.firstMatch(html)?.end ?? 0;
  final page = html.replaceRange(
    start,
    start,
    '<base href="${escapeHtmlAttribute('$folder')}">$_noReferrer'
    '${_policyTags([for (final policy in served) _asText(policy, folder, files)])}',
  );
  final relay =
      '''
(() => {
  'use strict';
  const state = JSON.parse(${jsonForInlineScript(jsonEncode(state))});
  const context = {theme: '${dark ? 'dark' : 'light'}', font: '', fontSize: '',
    language: ${jsonForInlineScript(language)}};
  let port = null;
  addEventListener('message', (event) => {
    const page = document.getElementById('artifact').contentWindow;
    if (port || event.source !== page ||
        event.data?.type !== 'artifact:connect') return;
    const channel = new MessageChannel();
    port = channel.port1;
    port.onmessage = ({data}) => {
      if (data?.type !== 'set' && data?.type !== 'call') return;
      document.getElementById('note').hidden = false;
      // The page showed the value before it was saved: what is saved, again.
      if (data.type === 'set') port.postMessage({type: 'state', state});
      port.postMessage({type: 'result', id: data.id,
        error: 'This app cannot save or use tools. Open it in a browser.'});
    };
    page.postMessage({type: 'artifact:connected', state}, '*', [channel.port2]);
    port.postMessage({type: 'context', context});
  });
})();
'''
          .replaceAll('</', r'<\/');
  final [ground, ink] = dark ? ['#121212', '#e5e5e5'] : ['#fff', '#262626'];
  return '<!doctype html><html lang="${escapeHtmlAttribute(language)}">'
      '<head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '$_noReferrer${_policyTags(around)}'
      '<style>html,body{margin:0;height:100%;background:$ground}'
      'body{display:flex;flex-direction:column}'
      '#artifact{flex:1;min-height:0;width:100%;border:0;'
      'color-scheme:${dark ? 'dark' : 'light'}}'
      '#note{margin:0;padding:8px 16px;font:13px/1.4 system-ui,sans-serif;'
      'color:$ink}</style></head><body>'
      '<script nonce="$kPageScriptNonce">$relay</script>'
      '<iframe id="artifact" title="${escapeHtmlAttribute(title)}" '
      'sandbox="${_sandbox(served)}" '
      'referrerpolicy="no-referrer" '
      'srcdoc="${escapeHtmlAttribute(page)}"></iframe>'
      '<p id="note" role="status" hidden>${escapeHtmlAttribute(noChanges)}</p>'
      '</body></html>';
}

/// Other sites are not told where the page is.
const _noReferrer = '<meta name="referrer" content="no-referrer">';

String _policyTags(List<String> policies) => [
  for (final policy in policies)
    if (policy.isNotEmpty)
      '<meta http-equiv="Content-Security-Policy" '
          'content="${escapeHtmlAttribute(policy)}">',
].join();

/// What the page's frame may do: of the app's own flags those that each of
/// [policies] with a `sandbox` leaves it. `allow-popups` always stays: no window
/// opens by it, a tapped link asks the app that way, which asks the user.
String _sandbox(List<String> policies) {
  final given = [
    for (final policy in policies)
      ?policy
          .split(';')
          .map((directive) => directive.toLowerCase().trim().split(_spaces))
          .where((words) => words.first == 'sandbox')
          .firstOrNull,
  ];
  return [
    for (final flag in ['allow-scripts', 'allow-forms', 'allow-modals'])
      if (given.every((words) => words.contains(flag))) flag,
    'allow-popups',
  ].join(' ');
}

final _spaces = RegExp(r'\s+');

/// A policy the page came with as a header, for the page as text: that has no
/// address of its own to be `'self'`, and its frame has the sandbox. Where the
/// server names the folder of all artifacts, a proxy may have changed the
/// address: it is [files] for the app.
String _asText(String policy, Uri folder, String files) => [
  for (final directive in policy.split(';'))
    if (!RegExp(
      r'^\s*(?:sandbox|frame-ancestors|report-uri|report-to)\b',
      caseSensitive: false,
    ).hasMatch(directive))
      directive
          .trim()
          .replaceAll("'self'", folder.origin)
          .replaceAll(RegExp(r'\S*/api/v1/artifacts/view/'), files),
].where((directive) => directive.isNotEmpty).join('; ');

/// The page [html] for a web view, with what the user is told of it.
ArtifactPage artifactPage(
  String html, {
  required String id,
  required String title,
  required Uri server,
  required String path,
  required bool closed,
  required List<String> policies,
  required Map<String, dynamic> state,
  required bool dark,
  required String language,
  required String noChanges,
}) {
  final folder = _under(server, path);
  return ArtifactPage(
    document: artifactHostPage(
      html,
      title: title,
      folder: folder,
      closed: closed,
      policies: policies,
      state: state,
      dark: dark,
      language: language,
      noChanges: noChanges,
    ),
    baseUrl: webEmbedBaseUrl('$folder'),
    hosts: [folder.origin],
    anySite: !closed,
    loadsOtherSites: closed && htmlPageLoadsOtherSites(html, folder: folder),
    webAddress: _under(server, '/artifacts/$id'),
  );
}

/// [path] on [server], which can be under a path of its own.
Uri _under(Uri server, String path) => Uri(
  scheme: server.scheme,
  host: server.host,
  port: server.hasPort ? server.port : null,
  path: '${server.path.replaceFirst(RegExp(r'/+$'), '')}$path',
);

/// [address] as one word of a policy.
String _policyAddress(Uri address) =>
    '$address'.replaceAll(RegExp(r"[\s;,']"), '');
