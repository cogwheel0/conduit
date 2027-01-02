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
import 'dart:math' show Random;

import 'package:conduit_core/network/network_address.dart';
import 'package:meta/meta.dart';

import '../web_embed/html_file_page.dart'
    show htmlPageLoadsOtherSites, htmlPageLoadsOwnFiles;
import '../web_embed/page_scripts.dart';
import '../web_embed/web_embed_document.dart'
    show
        escapeHtmlAttribute,
        jsonForInlineScript,
        webEmbedBaseUrl,
        webEmbedBlockedLinksScript,
        webEmbedBlockedNetworkScript;
import '../web_embed/web_view_host_rules.dart';

/// The longest page shown.
const int kArtifactPageMaxLength = 5 * 1024 * 1024;

/// The longest message of a page that is taken. The server has no limit.
const int kArtifactSaveMaxLength = 1024 * 1024;

/// How many of a page's saves can be without an answer at a time.
const int kArtifactSavesWaiting = 100;

/// The host page's last message: the page is gone from its frame for good.
const String kArtifactPageEnded = '{"type":"ended"}';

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
    this.opening = '',
    this.id = '',
    this.state = const {},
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

  /// [artifactWebAddress].
  final Uri webAddress;

  final String id;

  /// What the page had saved when it was opened, by key.
  final Map<String, dynamic> state;

  /// The part of the page's address that is good for this opening.
  final String opening;

  /// What to open, and to name, when a link of the page leads to [link]: the
  /// page can put its own address into one, and a link to another of its pages
  /// has it. That address goes nowhere: [webAddress] stands for it.
  Uri linkToOpen(Uri link) =>
      opening.isNotEmpty &&
          '$link'.toLowerCase().contains(opening.toLowerCase())
      ? webAddress
      : link;

  /// What the web view runs in every frame before the page's own scripts: a
  /// link goes to the app, and a page held to its own files has nothing else to
  /// reach the network with.
  String get frameScripts => [
    if (!anySite) ...[webEmbedBlockedNetworkScript, pageScriptNoncesScript],
    webEmbedBlockedLinksScript,
  ].join('\n');

  /// The rules WebKit holds the page by ([webViewHostRules]), as JSON; null
  /// for one that may load from any site.
  String? get contentRules =>
      anySite ? null : jsonEncode(webViewHostRules(hosts: hosts));

  @override
  String toString() => 'ArtifactPage()';
}

/// How a host page reaches the app that shows it, to save: [toHost] is a
/// JavaScript expression for a function that takes one message as JSON text,
/// and the app hands it messages by the global function [deliverName].
@immutable
final class ArtifactBridge {
  const ArtifactBridge({required this.toHost, required this.deliverName});

  final String toHost;
  final String deliverName;
}

/// The host page for the server's page [html], named [title], whose files are
/// under [folder]. The [policies] it came with hold it here too, whoever set
/// them, and one that is [closed] is held to its own files besides.
///
/// It answers the script the server puts into every page (`artifact_page.js`):
/// the page gets [state], what it saved, and the look. It saves by [bridge]
/// (`ArtifactSaving`), and not at all without one; it cannot use tools. It is
/// told so, and [refusal] says it to the user, once. What it asks to save beyond
/// [kArtifactSavesWaiting] or [kArtifactSaveMaxLength] is refused here, and
/// [notSaved] says so.
///
/// With [asksForFiles] it tries whether the web view reaches [folder] by itself,
/// and says [missingFiles] when it does not: the page's own files are loaded
/// without the headers, certificate or sign-in the app's client has for the
/// server.
///
/// A page that goes to another address by itself is put back, and [left] says
/// so. One that goes as soon as it is there, or again and again, is ended: its
/// frame goes, and nothing is answered any more. One that loads itself again is
/// left alone, unless it does so more than five times in a minute: then it is
/// ended too, and [restless] says that. The app hears of an end
/// ([kArtifactPageEnded]), and of nothing else here.
///
/// Only the document made here is answered, over a port of its own: what else
/// comes to be in its frame gets neither [state] nor a channel.
String artifactHostPage(
  String html, {
  required String title,
  required Uri folder,
  required bool closed,
  required List<String> policies,
  required Map<String, dynamic> state,
  required bool dark,
  required String language,
  required String refusal,
  required bool asksForFiles,
  required String missingFiles,
  required String left,
  required String restless,
  required String notSaved,
  ArtifactBridge? bridge,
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
  final random = Random.secure();
  // Known to this document alone.
  final word = [
    for (var i = 0; i < 4; i++)
      random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0'),
  ].join();
  final served = [for (final header in policies) ...header.split(',')];
  // First of all, before a doctype too, as in `withWebEmbedServerRule`.
  final page =
      '<base href="${escapeHtmlAttribute('$folder')}">$_noReferrer'
      '<script nonce="$kPageScriptNonce">(() => {'
      'document.currentScript.remove();'
      'const {port1, port2} = new MessageChannel();'
      'port1.onmessage = ({data, ports}) => { dispatchEvent('
      'new MessageEvent("message", {data, ports: [...ports], source: parent}));'
      // After the page's own script, which reads it first.
      'ports[0]?.addEventListener("message", ({data}) => {'
      'if (data.type === "state" || data.type === "change") '
      'ports[0].postMessage({type: "conduit:read"}); }); };'
      'parent.postMessage({type: "conduit:here", word: "$word"}, "*", [port2]);'
      'addEventListener("pagehide", '
      '() => parent.postMessage({type: "conduit:left", word: "$word"}, "*"), '
      'true);})()</script>'
      '${_policyTags([for (final policy in served) _asText(policy, folder, closed ? files : null)])}'
      '$html';
  final relay =
      '''
(() => {
  'use strict';
  let state = JSON.parse(${jsonForInlineScript(jsonEncode(state))});
  const context = {theme: '${dark ? 'dark' : 'light'}', font: '', fontSize: '',
    language: ${jsonForInlineScript(language)}};
  const say = (note) => { document.getElementById(note).hidden = false; };
  const notSaved = ${jsonForInlineScript(notSaved)};
  if ($asksForFiles) addEventListener('DOMContentLoaded', () => {
    const asked = new AbortController();
    const waited = setTimeout(() => asked.abort(), 10000);
    fetch(${jsonForInlineScript('$folder')},
        {cache: 'no-store', credentials: 'omit', signal: asked.signal})
      .then((answer) => { if (!answer.ok) throw answer.status; })
      .catch(() => say('missing'))
      .finally(() => { clearTimeout(waited); asked.abort(); });
  });
  const frame = () => document.getElementById('artifact');
  let door = null;
  let port = null;
  const toHost = ${bridge?.toHost ?? 'null'};
  // What pages asked to save and have no answer for, by a number of this
  // page's: one that was put back counts from the start again.
  const saves = new Map();
  let sequence = 0;
  // What the page was told and has not read yet: the keys of each, or null for
  // all. What it sets meanwhile gives way to that, and is told again once saved.
  let unread = [];
  const put = (message) => {
    if (!port) return;
    unread.push(message.changes ? Object.keys(message.changes) : null);
    port.postMessage(message);
  };
  // Tells the page what is saved. For a key it shows the newest value it has on
  // its way, whatever comes of the ones before.
  const tell = (message) => {
    const newer = Object.fromEntries([...saves]
      .filter(([id, save]) => save.port === port && id !== message.without)
      .map(([, save]) => [save.key, save.value]));
    if (message.type === 'state') {
      put({type: 'state', state: {...message.state, ...newer}});
      return;
    }
    const changes = Object.fromEntries(Object.entries(message.changes)
      .filter(([key]) => !Object.hasOwn(newer, key)));
    if (Object.keys(changes).length) put({type: 'change', changes});
  };
  const note = (words) => {
    const line = document.getElementById('saving');
    if (line.textContent !== words) line.textContent = words;
    line.hidden = !words;
  };
  // The last save taken when one was too much, which is said until one asked for
  // after it is saved; and the last one with an answer.
  let over = -1;
  let answered = 0;
  // Kept nowhere: the page hears it at once, not in the order it asked.
  const tooMuch = (own, id, key) => {
    const newer = [...saves.values()]
      .filter((save) => save.port === own && save.key === key).at(-1);
    const value = newer ? newer.value
      : Object.hasOwn(state, key) ? state[key] : null;
    put({type: 'change', changes: {[key]: value}});
    own.postMessage({type: 'result', id, error: notSaved});
    over = sequence;
    note(notSaved);
  };
  if (toHost) Object.defineProperty(window, ${jsonForInlineScript(bridge?.deliverName ?? '')}, {
    value: (payload) => {
      const message = JSON.parse(payload);
      if (message.type === 'saving') {
        note(message.note || (answered <= over ? notSaved : ''));
      } else if (message.type === 'result') {
        const save = saves.get(message.id);
        saves.delete(message.id);
        answered = message.id;
        if (message.error === undefined || message.kept) {
          state = {...state, [save.key]: save.value};
          if (save.value === null) delete state[save.key];
          // The page shows it already, unless it loaded itself again since, or
          // was told something else as it set this. Not said without need: a
          // newer one it just set would give way for a moment.
          if (port !== save.port || save.crossed) {
            tell({type: 'change', changes: {[save.key]: save.value}});
          }
        }
        save.port.postMessage({...message, id: save.id});
      } else {
        if (message.type === 'state') state = message.state;
        if (message.type === 'change') {
          state = Object.fromEntries(Object.entries({...state, ...message.changes})
            .filter(([, value]) => value !== null));
        }
        tell(message);
      }
    },
    writable: false,
    configurable: false,
  });
  let shown = Date.now();
  let gone = 0;
  let ended = false;
  let goes = null;
  let again = [];
  const hangUp = () => {
    port?.close();
    door?.close();
    port = door = null;
  };
  const end = (note) => {
    hangUp();
    say(note);
    ended = true;
    frame().remove();
    if (toHost) toHost(${jsonForInlineScript(kArtifactPageEnded)});
  };
  // Its document is gone. The same one says at once that it is there again.
  const leaves = () => {
    hangUp();
    const soon = Date.now() - shown < 2000;
    clearTimeout(goes);
    goes = setTimeout(() => {
      goes = null;
      if (soon || ++gone > 5) { end('left'); return; }
      say('left');
      shown = Date.now();
      frame().srcdoc = frame().srcdoc;
    }, 500);
  };
  addEventListener('message', (event) => {
    if (ended) return;
    // Its sender is gone by then, so it may name none: the word says that it is
    // the page's document, and no frame in it.
    if (event.data?.type === 'conduit:left' && event.data.word === '$word') {
      leaves();
      return;
    }
    if (event.source !== frame().contentWindow) return;
    if (event.data?.type === 'conduit:here' && event.data.word === '$word') {
      hangUp();
      if (goes !== null) {
        clearTimeout(goes);
        goes = null;
        const now = Date.now();
        again = [...again.filter((at) => now - at < 60000), now];
        if (again.length > 5) { end('restless'); return; }
      }
      door = event.ports[0];
      return;
    }
    if (!door || port || event.data?.type !== 'artifact:connect') return;
    const channel = new MessageChannel();
    const own = port = channel.port1;
    unread = [];
    own.onmessage = ({data}) => {
      if (data?.type === 'conduit:read') { unread.shift(); return; }
      if (data?.type !== 'set' && data?.type !== 'call') return;
      if (toHost && data.type === 'set') {
        const key = String(data.key);
        const save = {port: own, id: data.id, key, value: data.value ?? null,
          crossed: unread.some((keys) => keys === null || keys.includes(key))};
        const message = saves.size < $kArtifactSavesWaiting
          ? JSON.stringify({type: 'set', id: sequence + 1, key: save.key,
              value: save.value})
          : null;
        if (message === null || message.length > $kArtifactSaveMaxLength) {
          tooMuch(own, save.id, save.key);
          return;
        }
        saves.set(++sequence, save);
        toHost(message);
        return;
      }
      say('refused');
      // The page showed the value before it was saved: what is saved, again.
      if (data.type === 'set') own.postMessage({type: 'state', state});
      own.postMessage({type: 'result', id: data.id,
        error: 'This app cannot save or use tools. Open it in a browser.'});
    };
    door.postMessage({type: 'artifact:connected', state}, [channel.port2]);
    own.postMessage({type: 'context', context});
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
      '.note{margin:0;padding:8px 16px;font:13px/1.4 system-ui,sans-serif;'
      'color:$ink}</style></head><body>'
      '<script nonce="$kPageScriptNonce">$relay</script>'
      '<iframe id="artifact" title="${escapeHtmlAttribute(title)}" '
      'sandbox="${_sandbox(served)}" '
      'referrerpolicy="no-referrer" '
      'srcdoc="${escapeHtmlAttribute(page)}"></iframe>'
      '<p id="left" class="note" role="status" hidden>'
      '${escapeHtmlAttribute(left)}</p>'
      '<p id="restless" class="note" role="status" hidden>'
      '${escapeHtmlAttribute(restless)}</p>'
      '<p id="missing" class="note" role="status" hidden>'
      '${escapeHtmlAttribute(missingFiles)}</p>'
      '<p id="saving" class="note" role="status" hidden></p>'
      '<p id="refused" class="note" role="status" hidden>'
      '${escapeHtmlAttribute(refusal)}</p>'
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
/// address: it is [files] for the app. A page that may load from any site has
/// none: such an address can be another site's.
String _asText(String policy, Uri folder, String? files) => [
  for (final directive in policy.split(';'))
    if (!RegExp(
      r'^\s*(?:sandbox|frame-ancestors|report-uri|report-to)\b',
      caseSensitive: false,
    ).hasMatch(directive))
      directive
          .trim()
          .replaceAll("'self'", folder.origin)
          .replaceAllMapped(
            RegExp(r'\S*/api/v1/artifacts/view/'),
            (match) => files ?? match[0]!,
          ),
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
  required String refusal,
  required String missingFiles,
  required String left,
  required String restless,
  required String notSaved,
  ArtifactBridge? bridge,
}) {
  final folder = webClientAddress(server, path);
  final loadsOtherSites =
      closed && htmlPageLoadsOtherSites(html, folder: folder);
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
      refusal: refusal,
      bridge: bridge,
      // One sentence about missing parts is enough.
      asksForFiles:
          !loadsOtherSites && htmlPageLoadsOwnFiles(html, folder: folder),
      missingFiles: missingFiles,
      left: left,
      restless: restless,
      notSaved: notSaved,
    ),
    baseUrl: webEmbedBaseUrl('$folder'),
    hosts: [folder.origin],
    anySite: !closed,
    loadsOtherSites: loadsOtherSites,
    webAddress: artifactWebAddress(server, id),
    opening: folder.pathSegments.lastWhere((part) => part.isNotEmpty),
    id: id,
    state: state,
  );
}

/// Artifact [id] in the web client of [server], which asks for a sign-in: the
/// one address to open elsewhere or to share.
Uri artifactWebAddress(Uri server, String id) =>
    webClientAddress(server, '/artifacts/$id');

/// [path] on [server], which can be under a path of its own, with nothing else
/// of the saved address, and its host as a browser writes it.
Uri webClientAddress(Uri server, String path) => Uri(
  scheme: server.scheme,
  host: networkHost(server.host),
  port: server.hasPort ? server.port : null,
  path: '${server.path.replaceFirst(RegExp(r'/+$'), '')}$path',
);

/// [address] as one word of a policy.
String _policyAddress(Uri address) =>
    '$address'.replaceAll(RegExp(r"[\s;,']"), '');
