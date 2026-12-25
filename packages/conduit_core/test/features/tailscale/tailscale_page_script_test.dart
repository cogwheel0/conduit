import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_page_script.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:test/test.dart';

const _always = ServerTailscaleRouting.always;

/// Whether each frame, at its address below those above it, still has WebRTC
/// once [script] ran there. Null without Node.
List<Object?>? _hasWebRtc(String script, List<(String, List<String>)> frames) {
  final frameList = jsonEncode([
    for (final (address, above) in frames) {'href': address, 'above': above},
  ]);
  final ProcessResult run;
  try {
    run = Process.runSync('node', [
      '-e',
      '''
const vm = require('node:vm');
console.log(JSON.stringify($frameList.map(({href, above}) => {
  const frame = vm.createContext({URL, location: {href, ancestorOrigins: above},
    RTCPeerConnection: class {}});
  frame.window = frame;
  vm.runInContext(${jsonEncode(script)}, frame);
  return typeof frame.RTCPeerConnection === 'function';
})));''',
    ]);
  } on ProcessException {
    markTestSkipped('needs Node');
    return null;
  }
  check(because: '${run.stderr}', run.exitCode).equals(0);
  return jsonDecode(run.stdout as String) as List<Object?>;
}

void main() {
  late TailscaleRouter router;
  setUp(() {
    router = TailscaleRouter()
      ..setServerOverrides(const [
        (url: 'https://ai.harbour.lan:8443', routing: _always),
        (url: 'http://[fd00::12]:3000', routing: _always),
        (url: 'https://pier.example', routing: ServerTailscaleRouting.never),
      ]);
  });

  test('a page of a server set to Always is without WebRTC in every frame', () {
    final script = tailscalePageScript(
      router,
      page: Uri.parse('https://AI.harbour.lan/board'),
    );
    final has = _hasWebRtc(script, [
      ('https://ai.harbour.lan/board', ['https://embed.conduit.local']),
      // A sandboxed page's frames see no more than this of it.
      ('about:srcdoc', ['null', 'https://embed.conduit.local']),
      ('https://camera.example/', ['null', 'https://embed.conduit.local']),
    ]);
    if (has == null) return;
    check(has).deepEquals([false, false, false]);
  });

  test('any other page keeps it, but where it goes on to such a server', () {
    final script = tailscalePageScript(
      router,
      page: Uri.parse('https://pier.example/'),
    );
    final has = _hasWebRtc(script, [
      ('https://pier.example/', []),
      ('about:blank', ['https://pier.example']),
      ('https://harbour.lan/', []),
      ('https://ai.harbour.lan.example/', []),
      ('https://ai.harbour.lan/sign-in', []),
      ('https://ai.harbour.lan./', []),
      ('http://[fd00::12]:3000/', []),
      ('about:blank', ['https://ai.harbour.lan:8443']),
      ('https://camera.example/', ['https://ai.harbour.lan']),
      // In a sandboxed page, which may be such a server's.
      ('https://camera.example/', ['null', 'https://embed.conduit.local']),
      // The sandboxed page itself, and a page in no sandbox below ours.
      ('https://pier.example/', ['https://embed.conduit.local']),
      (
        'https://camera.example/',
        ['https://pier.example', 'https://embed.conduit.local'],
      ),
    ]);
    if (has == null) return;
    check(has).deepEquals([
      ...[true, true, true, true],
      ...[false, false, false, false, false],
      ...[false, true, true],
    ]);
  });

  test('an address is the same server however a page writes it', () {
    for (final saved in ['100.64.1.5', '[::ffff:100.64.1.5]']) {
      router.setServerOverrides([
        (url: 'http://$saved:3000', routing: _always),
      ]);
      final has = _hasWebRtc(
        tailscalePageScript(router, page: Uri.parse('https://pier.example/')),
        [
          ('http://100.64.1.5:3000/', []),
          ('http://[::ffff:100.64.1.5]:3000/', []),
          ('http://[::ffff:6440:105]/', []),
          ('about:blank', ['http://[::ffff:6440:105]:3000']),
          ('http://[::ffff:6440:106]/', []),
          ('http://[::6440:105]/', []),
        ],
      );
      if (has == null) return;
      check(
        because: saved,
        has,
      ).deepEquals([false, false, false, false, true, true]);
    }
  });

  test('no server set to Always: no script, unless one may be', () {
    router.setServerOverrides(const [
      (url: 'https://pier.example', routing: ServerTailscaleRouting.never),
    ]);
    final page = Uri.parse('https://pier.example/');
    check(tailscalePageScript(router, page: page)).isEmpty();
    final draft = tailscalePageScript(
      router,
      page: page,
      alsoAlways: ['pier.example'],
    );
    final unread = tailscalePageScript(
      router..setServerOverrides(const [], complete: false, heldBack: true),
      page: page,
    );
    for (final script in [draft, unread]) {
      final has = _hasWebRtc(script, [('https://pier.example/', [])]);
      if (has == null) return;
      check(has).deepEquals([false]);
    }
  });
}
