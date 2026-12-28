import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/run_node.dart';

const _id = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
const _secret = 'heron.token-of_this.session';
const _path = '/api/v1/artifacts/view/$_secret/';

final _api = NotifierProvider<_Account, ApiService?>(_Account.new);

final class _Account extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  set now(ApiService? value) => state = value;
}

/// An Open WebUI that opens one artifact.
final class _Server {
  late final HttpServer http;
  late final ProviderContainer container;
  late final WorkerManager workers;

  /// What the page is, and what the two requests are answered with.
  String page = '<!doctype html><html><head></head><body>Card</body></html>';
  Object? view = {
    'path': _path,
    'closed': false,
    'tools': <Object>[],
    'state': {'name': '</script>Ada'},
  };
  bool? closed = false;
  List<String> policies = [];
  int viewStatus = 200;
  int pageStatus = 200;
  void Function()? beforePage;
  final asked = <List<Object?>>[];

  static Future<_Server> start({String under = ''}) async {
    final server = _Server();
    server.http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.http.listen((request) async {
      final body = await utf8.decodeStream(request);
      server.asked.add([
        request.uri.path,
        body.isEmpty ? null : jsonDecode(body),
      ]);
      final response = request.response;
      if (request.uri.path.endsWith('/view')) {
        response
          ..statusCode = server.viewStatus
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode(switch (server.view) {
              final Map<String, Object?> view => {
                ...view,
                'closed': server.closed,
              },
              final other => other,
            }),
          );
      } else {
        server.beforePage?.call();
        response
          ..statusCode = server.pageStatus
          ..headers.contentType = ContentType.html
          ..headers.set('Content-Security-Policy', server.policies)
          ..write(server.page);
      }
      await response.close();
    });
    server.workers = WorkerManager();
    server.container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => ref.watch(_api)),
        workerManagerProvider.overrideWithValue(server.workers),
      ],
    );
    server.signIn(under);
    addTearDown(() async {
      server.container.dispose();
      server.workers.dispose();
      await server.http.close(force: true);
    });
    return server;
  }

  String get origin => 'http://127.0.0.1:${http.port}';

  void signIn([String under = '']) =>
      container.read(_api.notifier).now = ApiService(
        serverConfig: ServerConfig(
          id: 'shed',
          name: 'Shed',
          url: '$origin$under',
        ),
        workerManager: workers,
        authToken: 'signed-in',
      );

  Future<ArtifactPage> open({ArtifactBridge? bridge}) =>
      container.read(openArtifactProvider)(
        const MadeArtifact(id: _id, title: 'Gift "card"'),
        dark: true,
        language: 'en',
        bridge: bridge,
      );
}

/// The policies of the page [html], in order.
List<String> _policies(String html) => [
  for (final tag in RegExp(
    '<meta http-equiv="Content-Security-Policy" content="([^"]*)">',
  ).allMatches(html))
    _text(tag[1]!),
];

/// The page in the frame of [html].
String _frame(String html) =>
    _text(RegExp('srcdoc="([^"]*)"').firstMatch(html)![1]!);

String _text(String attribute) => attribute
    .replaceAll('&#39;', "'")
    .replaceAll('&quot;', '"')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');

/// Runs the host page [html] in node, and the document in its frame with
/// `start()`; time moves by `passes()`.
String _running(String html) {
  String script(String html) => RegExp(
    '<script nonce="conduit">(.*?)</script>',
    dotAll: true,
  ).firstMatch(html)![1]!;
  return '''
let now = 1e6;
Date.now = () => now;
let waits = [];
const passes = (time) => {
  now += time;
  const due = waits.filter((wait) => wait.at <= now);
  waits = waits.filter((wait) => wait.at > now);
  for (const wait of due) wait.run();
};
const parts = {}, heard = [], got = [], closed = [], pages = [];
const inFrame = {postMessage: () => got.push('by the window')};
const frame = parts.artifact = {contentWindow: inFrame, srcdoc: 'page',
  remove() { this.removed = true; }};
const say = (data, ports = []) => {
  for (const hear of heard) hear({data, ports, source: inFrame});
};
new Function('document', 'addEventListener', 'setTimeout', 'clearTimeout',
  ${jsonEncode(script(html))})(
  {getElementById: (id) => parts[id] ??= {hidden: true}},
  (type, hear) => { if (type === 'message') heard.push(hear); },
  (run, time) => { const wait = {run, at: now + time}; waits.push(wait); return wait; },
  (wait) => { waits = waits.filter((other) => other !== wait); });
// What a frame in the page says.
const inside = (data) => {
  for (const hear of heard) hear({data, ports: [], source: {}});
};
let leaves;
// The document of the page starts, or starts again.
const start = () => new Function('document', 'parent', 'addEventListener',
  'dispatchEvent', 'MessageEvent', ${jsonEncode(script(_frame(html)))})(
  {currentScript: {remove: () => {}}},
  {postMessage: (data, _, ports) => say(data, ports)},
  (type, hear) => { if (type === 'pagehide') leaves = hear; },
  ({data, ports}) => {
    got.push(data.type + ' ' + JSON.stringify(data.state).includes('Ada'));
    ports[0].on('close', () => closed.push(got.length));
    const page = {port: ports[0], state: data.state, told: []};
    ports[0].on('message', (message) => page.told.push(message));
    pages.push(page);
    ports[0].start();
  },
  function (_, init) { Object.assign(this, init); });
const asks = async () => {
  say({type: 'artifact:connect'});
  for (let n = 0; n < 20; n++) await new Promise(setImmediate);
  return got.length;
};
''';
}

final class _Log implements LogSink {
  _Log(this.said);

  final List<String> said;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => said.add('$message $error $stackTrace');
}

void main() {
  test('a page opens at its current version, and loads from where the server '
      'lets it', () async {
    final server = await _Server.start();
    final page = await server.open();
    check(server.asked).deepEquals([
      [
        '/api/v1/artifacts/$_id/view',
        {'origin': server.origin},
      ],
      [_path, null],
    ]);
    check(page.hosts).deepEquals([server.origin]);
    check(page.webAddress).equals(Uri.parse('${server.origin}/artifacts/$_id'));
    check(page.loadsOtherSites).isFalse();
    check(page.document)
      ..contains('&lt;body&gt;Card')
      ..contains('title="Gift &quot;card&quot;"')
      // The saved words end no script of ours.
      ..not((it) => it.contains('</script>Ada'));
    check(page.anySite).isTrue();
    check(page.contentRules).isNull();
    check(page.frameScripts).equals(webEmbedBlockedLinksScript);
    check(_policies(page.document)).deepEquals(["form-action 'none'"]);
    check(_policies(_frame(page.document))).isEmpty();

    // What the server's admin asks for, in the page's own words.
    server.policies = [
      "sandbox allow-scripts; img-src 'self' https://tides.example, "
          "frame-ancestors 'self'; font-src 'none'",
      'style-src https://cdn.example/api/v1/artifacts/view/',
    ];
    check(_policies(_frame((await server.open()).document))).deepEquals([
      'img-src ${server.origin} https://tides.example',
      "font-src 'none'",
      'style-src https://cdn.example/api/v1/artifacts/view/',
    ]);
  });

  test('a page that may call tools reaches its own files alone', () async {
    final server = await _Server.start()
      ..closed = true;
    final page = await server.open();
    check(page.anySite).isFalse();
    check(page.contentRules!).contains('127');
    check(page.frameScripts)
      ..contains(webEmbedBlockedNetworkScript)
      ..contains(webEmbedBlockedLinksScript);
    check(page.hosts).deepEquals([server.origin]);
    final [policy, scripts] = _policies(page.document);
    check(policy)
      ..startsWith("default-src 'none'")
      ..contains('${server.origin}/api/v1/artifacts/view/')
      ..not((it) => it.contains(_secret))
      ..not((it) => it.contains('https:'));
    check(scripts).startsWith('script-src');

    check(_policies(_frame(page.document))).isEmpty();

    // Every policy it came with holds it too, the server's own and one that a
    // proxy adds, each with the address the app uses.
    server.policies = [
      "sandbox allow-scripts allow-forms allow-modals; default-src 'none'; "
          'img-src data: http://inside.example/api/v1/artifacts/view/',
      "script-src 'none'; img-src 'self' "
          'http://inside.example/ui/api/v1/artifacts/view/$_secret/',
    ];
    final files = '${server.origin}/api/v1/artifacts/view/';
    check(_policies(_frame((await server.open()).document))).deepEquals([
      "default-src 'none'; img-src data: $files",
      "script-src 'none'; img-src ${server.origin} $files$_secret/",
    ]);

    // One that does not say is held too.
    server.closed = null;
    check((await server.open()).anySite).isFalse();
  });

  test('the base and the policies stand first in a page, before a doctype', () async {
    final server = await _Server.start()
      ..policies = ["script-src 'none'"];
    for (final beginning in [
      '<!doctype html>',
      '',
      '<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2//EN">',
      '<p>0</p><!doctype html>',
      '<!doctype html><script>0</script>',
    ]) {
      server.page = '$beginning<p>Tides</p>';
      final frame = _frame((await server.open()).document);
      check(because: beginning, frame)
        ..startsWith('<base href="${server.origin}')
        ..endsWith('content="script-src &#39;none&#39;">${server.page}');
    }
  });

  test('only the document of the page gets what it saved, and one that is '
      'ended gets nothing more', () async {
    final server = await _Server.start();
    final html = (await server.open()).document;
    final did = runNode('''
${_running(html)}
(async () => {
  const counts = {};
  const {port1, port2} = new MessageChannel();
  port1.onmessage = () => got.push('by a port of its own');
  say({type: 'conduit:here', word: 'a guess'}, [port2]);
  counts.another = await asks();
  start();
  counts.own = await asks();
  passes(3000);
  leaves();
  counts.inItsPlace = await asks();
  passes(500);
  start();
  counts.putBack = await asks();
  leaves();
  passes(500);
  start();
  counts.ended = await asks();
  console.log(JSON.stringify(
    {counts, got, closed: closed.length, removed: frame.removed,
     says: Object.keys(parts).filter((id) => parts[id].hidden === false)}));
  process.exit();
})();''');
    if (did == null) return;
    check(did as Map<String, dynamic>).deepEquals({
      'counts': {
        'another': 0,
        'own': 1,
        'inItsPlace': 1,
        'putBack': 2,
        'ended': 2,
      },
      'got': ['artifact:connected true', 'artifact:connected true'],
      'closed': 2,
      'removed': true,
      'says': ['left'],
    });
  });

  test('a page that loads itself again goes on, unless it never stops: then '
      'the app hears that it is gone, which no frame in it can say', () async {
    final server = await _Server.start();
    final page = await server.open(
      bridge: const ArtifactBridge(toHost: 'appTakes', deliverName: 'deliver'),
    );
    final did = runNode('''
const sent = [];
globalThis.window = {};
globalThis.appTakes = (message) => sent.push(message);
${_running(page.document)}
(async () => {
  const seen = () => ({got: got.length, removed: frame.removed === true,
    sent: [...sent],
    says: Object.keys(parts).filter((id) => parts[id].hidden === false)});
  const again = async (time) => {
    passes(time);
    leaves();
    start();
    await asks();
    passes(500);
  };
  start();
  await asks();
  for (const data of ['conduit:left',
      {type: 'conduit:left', word: 'a guess'}]) {
    for (let n = 0; n < 3; n++) {
      inside(data);
      passes(500);
    }
  }
  const claimed = seen();
  await again(100);
  const once = seen();
  for (let n = 0; n < 10; n++) await again(15000);
  const steady = seen();
  for (let n = 0; n < 6; n++) await again(100);
  console.log(JSON.stringify({claimed, once, steady, endless: seen()}));
  process.exit();
})();''');
    if (did == null) return;
    check(did as Map<String, dynamic>).deepEquals({
      'claimed': {
        'got': 1,
        'removed': false,
        'sent': <String>[],
        'says': <String>[],
      },
      'once': {
        'got': 2,
        'removed': false,
        'sent': <String>[],
        'says': <String>[],
      },
      'steady': {
        'got': 12,
        'removed': false,
        'sent': <String>[],
        'says': <String>[],
      },
      'endless': {
        'got': 13,
        'removed': true,
        'sent': ['{"type":"ended"}'],
        'says': ['restless'],
      },
    });
  });

  test('a page shows the newest value it has on its way, whatever comes of '
      'the ones before it', () async {
    final server = await _Server.start();
    final page = await server.open(
      bridge: const ArtifactBridge(toHost: 'appTakes', deliverName: 'deliver'),
    );
    final did = runNode('''
const sent = [];
globalThis.window = {};
globalThis.appTakes = (message) => sent.push(JSON.parse(message));
${_running(page.document)}
(async () => {
  const tick = async () => {
    for (let n = 0; n < 20; n++) await new Promise(setImmediate);
  };
  const connect = async () => {
    start();
    await asks();
    passes(500);
    await tick();
    return pages.at(-1);
  };
  const set = async (page, id, key, value) => {
    page.port.postMessage({type: 'set', id, key, value});
    await tick();
    return sent.at(-1).id;
  };
  const deliver = async (message) => {
    window.deliver(JSON.stringify(message));
    await tick();
  };
  const page = await connect();
  page.told.length = 0;
  const saved = (id) => deliver({type: 'result', id, value: null});
  const refuse = async (id, state) => {
    window.deliver(JSON.stringify({type: 'state', without: id, state}));
    // However long the host page takes to hear the page.
    passes(5000);
    await deliver({type: 'result', id, error: 'no'});
  };
  // Nothing else was said: the page is only told that it is saved.
  await saved(await set(page, 0, 'items', 2));
  const first = await set(page, 1, 'name', 'x');
  const older = await set(page, 2, 'items', 3);
  await refuse(first, {items: 2});
  const newer = await set(page, 3, 'items', 4);
  await saved(older);
  await deliver({type: 'change', changes: {items: 7, done: true}});
  await saved(newer);
  // Set once the page has read what it was put back to: nothing undid it. The
  // host page hears of the newer one only after the older one is saved.
  const settled = await set(page, 40, 'items', 5);
  page.port.postMessage({type: 'set', id: 41, key: 'items', value: 6});
  await saved(settled);
  await saved(sent.at(-1).id);
  // Set as the page is put back: the host page hears of it after that.
  const refused = await set(page, 4, 'name', 'y');
  page.port.postMessage({type: 'set', id: 5, key: 'items', value: 5});
  await refuse(refused, {items: 4});
  await saved(sent.at(-1).id);
  console.log(JSON.stringify(page.told.map(({type, state, changes, id}) =>
    state ?? changes ?? id)));
  process.exit();
})();''');
    if (did == null) return;
    check(did as List<Object?>).deepEquals([
      0,
      {'items': 3},
      1,
      2,
      {'done': true},
      3,
      40,
      41,
      {'items': 4},
      4,
      {'items': 5},
      5,
    ]);
  });

  test('a page that asks to save too much is told so at once, and what was '
      'taken goes on', () async {
    final server = await _Server.start();
    final page = await server.open(
      bridge: const ArtifactBridge(toHost: 'appTakes', deliverName: 'deliver'),
    );
    final did = runNode('''
const sent = [];
globalThis.window = {};
globalThis.appTakes = (message) => sent.push(JSON.parse(message));
${_running(page.document)}
(async () => {
  const tick = async () => {
    for (let n = 0; n < 20; n++) await new Promise(setImmediate);
  };
  start();
  await asks();
  const page = pages.at(-1);
  page.told.length = 0;
  const set = (id, key, value) =>
    page.port.postMessage({type: 'set', id, key, value});
  const seen = async () => {
    await tick();
    const told = page.told.splice(0).map(({type, changes, error}) =>
      changes ?? (error === undefined ? type : 'refused'));
    return {sent: sent.length, told,
      note: parts.saving?.hidden === false ? parts.saving.textContent : ''};
  };
  const saved = (id) => {
    window.deliver(JSON.stringify({type: 'result', id, value: null}));
    window.deliver(JSON.stringify({type: 'saving', note: ''}));
  };
  const looks = [];
  for (let id = 1; id <= $kArtifactSavesWaiting; id++) set(id, 'n', id);
  looks.push(await seen());
  set(101, 'n', 'late');
  set(102, 'name', 'late');
  set(103, 'toString', 'late');
  looks.push(await seen());
  saved(sent[0].id);
  looks.push(await seen());
  set(104, 'n', 104);
  await tick();
  for (const {id} of sent.slice(1, -1)) saved(id);
  const before = await seen();
  looks.push({...before, told: before.told.length});
  saved(sent.at(-1).id);
  looks.push(await seen());
  set(105, 'n', 'a'.repeat($kArtifactSaveMaxLength));
  looks.push(await seen());
  console.log(JSON.stringify(looks));
  process.exit();
})();''');
    if (did == null) return;
    final note = CoreStrings.of('en').artifactSaveFailed;
    check(did as List<Object?>).deepEquals([
      {'sent': 100, 'told': <Object?>[], 'note': ''},
      {
        'sent': 100,
        'told': [
          {'n': 100},
          'refused',
          {'name': '</script>Ada'},
          'refused',
          {'toString': null},
          'refused',
        ],
        'note': note,
      },
      {
        'sent': 100,
        'told': ['result'],
        'note': note,
      },
      {'sent': 101, 'told': 99, 'note': note},
      {
        'sent': 101,
        'told': ['result'],
        'note': '',
      },
      {
        'sent': 101,
        'told': [
          {'n': 104},
          'refused',
        ],
        'note': note,
      },
    ]);
  });

  test('a page that loaded itself again hears what was saved before, but not '
      'over what it asked to save since', () async {
    final server = await _Server.start();
    final page = await server.open(
      bridge: const ArtifactBridge(toHost: 'appTakes', deliverName: 'deliver'),
    );
    final did = runNode('''
const sent = [];
globalThis.window = {};
globalThis.appTakes = (message) => sent.push(JSON.parse(message));
${_running(page.document)}
(async () => {
  const tick = async () => {
    for (let n = 0; n < 20; n++) await new Promise(setImmediate);
  };
  const connect = async () => {
    start();
    await asks();
    passes(500);
    await tick();
    return pages.at(-1);
  };
  const set = async (page, id, key, value) => {
    page.port.postMessage({type: 'set', id, key, value});
    await tick();
    return sent.at(-1).id;
  };
  const deliver = async (message) => {
    window.deliver(JSON.stringify(message));
    await tick();
  };
  const first = await connect();
  const shown = await set(first, 1, 'shown', 1);
  const over = await set(first, 2, 'over', 1);
  const lost = await set(first, 3, 'lost', 1);
  leaves();
  const second = await connect();
  const later = await set(second, 1, 'over', 2);
  second.told.length = 0;
  await deliver({type: 'result', id: shown, value: null});
  await deliver({type: 'result', id: over, value: null});
  await deliver({type: 'result', id: lost, error: 'who knows', kept: true});
  await deliver({type: 'result', id: later, value: null});
  await deliver({type: 'change', changes: {gone: null, name: null, more: 5}});
  leaves();
  const third = await connect();
  console.log(JSON.stringify({told: second.told, state: third.state}));
  process.exit();
})();''');
    if (did == null) return;
    check(did as Map<String, dynamic>).deepEquals({
      'told': [
        {
          'type': 'change',
          'changes': {'shown': 1},
        },
        {
          'type': 'change',
          'changes': {'lost': 1},
        },
        {'type': 'result', 'id': 1, 'value': null},
        {
          'type': 'change',
          'changes': {'gone': null, 'name': null, 'more': 5},
        },
      ],
      'state': {'shown': 1, 'over': 2, 'lost': 1, 'more': 5},
    });
  });

  test('a frame may do what the app and every policy allow', () async {
    final server = await _Server.start();
    const all = 'allow-scripts allow-forms allow-modals allow-popups';
    for (final (policies, flags) in [
      (<String>[], all),
      (["img-src 'self'"], all),
      // Open WebUI's own, for a page without tools and for one with them.
      (
        [
          'sandbox allow-scripts allow-forms allow-modals allow-downloads '
              'allow-popups',
        ],
        all,
      ),
      (['sandbox allow-scripts allow-forms allow-modals; img-src data:'], all),
      (
        ['sandbox allow-same-origin allow-scripts'],
        'allow-scripts allow-popups',
      ),
      (
        [
          'img-src data:;  SANDBOX  Allow-Forms , sandbox allow-scripts allow-forms',
        ],
        'allow-forms allow-popups',
      ),
      (['sandbox'], 'allow-popups'),
    ]) {
      server.policies = policies;
      check(
        because: '$policies',
        (await server.open()).document,
      ).contains('sandbox="$flags"');
    }
  });

  test('a server under a path of its own keeps it', () async {
    final server = await _Server.start(under: '/ui/');
    final page = await server.open();
    check(server.asked.map((asked) => asked.first))
        .deepEquals(['/ui/api/v1/artifacts/$_id/view', '/ui$_path']);
    check(page.webAddress)
        .equals(Uri.parse('${server.origin}/ui/artifacts/$_id'));
  });

  test('a link that carries the address of the page opens the web client '
      'instead', () async {
    final server = await _Server.start();
    final page = await server.open();
    final own = Uri.parse('http://127.0.0.1:${server.http.port}$_path');
    for (final link in [
      own.resolve('about.html'),
      Uri.parse('https://tides.example/?from=${Uri.encodeComponent('$own')}'),
      Uri.parse('https://tides.example/${_secret.toUpperCase()}'),
    ]) {
      check(page.linkToOpen(link)).equals(page.webAddress);
    }
    final other = Uri.parse('https://tides.example/a?b=c');
    check(page.linkToOpen(other)).equals(other);
  });

  test(
    'only a page held to its own files says that others are missing',
    () async {
      final server = await _Server.start()
        ..page = '<img src="//cdn.example/a.png">';
      for (final closed in [true, false]) {
        server.closed = closed;
        check((await server.open()).loadsOtherSites).equals(closed);
      }
    },
  );

  test('a save sends one key as it is, and the page that sent it', () async {
    final server = await _Server.start();
    for (final (key, value) in [
      ('packed', null),
      // Names the app keeps things of its own under in a chat.
      (
        'metadata',
        {
          'z': 1,
          'metadata': {'openrouterFileAnnotationsV1': 'example'},
          'files': [
            {'name': 'a.txt', 'direct_extracted_text': 'example'},
          ],
          'error': {'conduitError': 'example'},
          'a': [1e21, 0.1, 9007199254740991, -1, null, '\u2028'],
        },
      ),
    ]) {
      server.asked.clear();
      await server.container
          .read(apiServiceProvider)!
          .saveArtifactState(_id, key, value, client: 'page-1');
      check(jsonEncode(server.asked)).equals(
        jsonEncode([
          [
            '/api/v1/artifacts/$_id/state/update',
            {
              'changes': {key: value},
              'client_id': 'page-1',
            },
          ],
        ]),
      );
    }
  });

  test('each refusal says why, and nothing of the address', () async {
    final server = await _Server.start();
    final said = <String>[];
    DebugLogger.sink = _Log(said);
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    Future<void> refused(ArtifactRefusal reason) async {
      Object? error;
      try {
        await server.open();
      } catch (caught) {
        error = caught;
      }
      check(error).isA<ArtifactRefusedException>()
        ..has((e) => e.reason, 'reason').equals(reason)
        ..has((e) => '$e', 'text').not((it) => it.contains(_secret));
    }

    for (final (status, reason) in [
      (401, ArtifactRefusal.signedOut),
      (403, ArtifactRefusal.notAllowed),
      (404, ArtifactRefusal.gone),
      (500, ArtifactRefusal.failed),
    ]) {
      server
        ..viewStatus = status
        ..pageStatus = 200;
      await refused(reason);
      server
        ..viewStatus = 200
        ..pageStatus = status;
      await refused(reason);
    }
    server.pageStatus = 200;

    final view = server.view;
    for (final path in [
      'https://elsewhere.example/api/v1/artifacts/view/a/',
      '//elsewhere.example/',
      '/api/v1/artifacts/view/../../users/',
      null,
    ]) {
      server.view = {'path': path};
      await refused(ArtifactRefusal.failed);
    }
    server.view = view;

    server.page = 'x' * (kArtifactPageMaxLength + 1);
    await refused(ArtifactRefusal.tooLarge);

    server
      ..page = ''
      ..beforePage = server.signIn;
    await refused(ArtifactRefusal.signedOut);

    server.container.read(_api.notifier).now = null;
    await refused(ArtifactRefusal.signedOut);

    server.signIn();
    await server.http.close(force: true);
    await refused(ArtifactRefusal.offline);
    check(said.join('\n')).not((it) => it.contains(_secret));
  });
}
