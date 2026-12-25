import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/mcp_apps/mcp_app_host_page.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';

const _serverPolicy =
    "default-src 'none'; script-src 'unsafe-inline' blob: "
    "https://cdn.tides.example; frame-src https://map.example";

String _page({
  String html =
      '<!doctype html><html><head><script>start()</script></head>'
      '<body><script src="https://cdn.tides.example/a.js"></script></body></html>',
  List<Object?> resourceDomains = const ['https://cdn.tides.example'],
  String csp = _serverPolicy,
}) => mcpAppHostPage(
  OpenWebUiMcpAppResource(
    html: html,
    csp: csp,
    ui: {
      'csp': {'resourceDomains': resourceDomains},
    },
  ),
  title: 'Tide "board"',
  bridge: 'nativeBridge',
  deliverName: 'deliver',
);

/// Runs [script] in node, and gives what it printed.
String? _node(String script) {
  try {
    final run = Process.runSync('node', ['-p', script]);
    expect(run.exitCode, 0, reason: '${run.stderr}');
    return '${run.stdout}'.trim();
  } on ProcessException {
    // CI has node: missing there, the test must not go quiet.
    if (Platform.environment['CI'] == 'true') rethrow;
    markTestSkipped('node, which runs the page, is not on the PATH');
    return null;
  }
}

void main() {
  test('an app runs in a frame of an origin of its own, and only its script '
      'elements and handlers run', () {
    final page = ComposedPage(_page());
    expect(page.sandbox, {'allow-scripts', 'allow-forms'});
    expect(page.policies.first, _serverPolicy);
    page.expectOnlyItsScripts(hosts: ['blob:', 'https://cdn.tides.example']);
    // Its page as written, after the host's tags.
    expect(page.frame, startsWith('<!doctype html>'));
    expect(page.frame, contains('<script nonce="conduit">start()</script>'));
  });

  test('what is no host adds nothing to the policy', () {
    final page = ComposedPage(
      _page(
        resourceDomains: ["'unsafe-inline'", 'x; script-src *', 'a b', 7],
        csp: "default-src 'none'; script-src 'unsafe-inline' blob:",
      ),
    );
    page.expectOnlyItsScripts(hosts: ['blob:']);
  });

  test('an app that starts only inside a host starts, with its own result', () {
    final page = File('test/fixtures/mcp_apps/parent_widget.js')
        .readAsStringSync();
    final painted = _node('''
const bridgeScript = ${jsonEncode(mcpAppFrameScript())};
const deliverName = 'deliver';
globalThis.MessageChannel = class {
  constructor() {
    this.port2 = {};
    this.port1 = {postMessage: (payload) => receive(payload)};
    globalThis.deliver = (payload) => this.port1.onmessage({data: {host: payload}});
  }
};
$page''');
    if (painted == null) return;
    expect(painted, 'crate 7 | ui/initialize, ui/notifications/initialized');
  });

  test("the host page hears the app's own window alone, and answers over the "
      'port that came first', () {
    final relay = RegExp(
      r'<script nonce="conduit">(.*?)</script>',
      dotAll: true,
    ).firstMatch(_page())![1]!.replaceAll(r'<\/', '</');
    final heard = _node('''
const heard = [];
const app = {}, site = {};
let listener;
globalThis.window = globalThis;
globalThis.document = {getElementById: () => ({contentWindow: app})};
globalThis.addEventListener = (_, run) => { listener = run; };
globalThis.nativeBridge = (payload) => heard.push('host: ' + payload);
const port = (name) => ({postMessage: (m) => heard.push(name + ': ' + JSON.stringify(m))});
(0, eval)(${jsonEncode(relay)});
const say = (source, data, ports = []) => listener({source, data, ports});
const rpc = {jsonrpc: '2.0', method: 'x'};
deliver('too early');
const theirs = port('site'), own = port('app'), later = port('later');
say(site, 'conduit:app', [theirs]);
say(app, rpc);
say(app, 'conduit:app', [own]);
own.onmessage({data: 'hello'});
own.onmessage({data: {not: 'text'}});
// A page that took the app's place, and a site in one of its frames.
say(app, 'conduit:app', [later]);
say(site, rpc);
// Posted to window.top: back to the app's script, not to the host.
say(app, rpc);
deliver('answer');
heard.join('\\n')''');
    if (heard == null) return;
    expect(heard.split('\n'), [
      'host: hello',
      'app: {"top":{"jsonrpc":"2.0","method":"x"}}',
      'app: {"host":"answer"}',
    ]);
  });
}
