import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/server_version_compat.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';
import 'package:test/test.dart';

/// The live server terminal's preview of [port] (the fake terminal's dev
/// server, which serves `/about` and `style.css`), as the server [version]
/// allows it.
Future<void> expectLivePortPreview(
  TerminalsService terminals,
  TerminalPortRef port, {
  required String? version,
  required ApiService api,
}) async {
  if (ServerVersionCompat.knownAtLeast(version, '0.14.2') == true) {
    // Open WebUI 0.14.2 opens a machine's ports only in its own browser,
    // and answers 403 to its port proxy.
    await expectLater(
      terminals.previewPort(port),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      ),
    );
    return;
  }
  // The preview lands on the page asked for; a request with Open WebUI's
  // proxy prefix in it loses the prefix.
  final preview = await terminals.previewPort(port);
  expect(preview.scripts, isNotEmpty);
  final client = HttpClient();
  addTearDown(() => client.close(force: true));
  final entry = Uri.parse(preview.url);
  final first = await client.getUrl(
    entry.replace(queryParameters: <String, String>{'to': '/about'}),
  );
  first.followRedirects = false;
  final keyed = await first.close();
  expect(keyed.headers.value('location'), '/about');
  final cookie = keyed.cookies.single;
  await keyed.drain<void>();
  final about = await client.getUrl(entry.replace(path: '/about'));
  about.cookies.add(cookie);
  final shown = await about.close();
  expect(await utf8.decoder.bind(shown).join(), contains('About the Log'));
  // Open WebUI 0.13.5 serves its terminals as machines.
  final root = await api.servesMachines() == true ? 'machines' : 'terminals';
  final style = await client.getUrl(
    entry.replace(path: '/api/v1/$root/buildbox/proxy/${port.port}/style.css'),
  );
  style.cookies.add(cookie);
  final css = await style.close();
  expect(css.statusCode, HttpStatus.ok);
  expect(await utf8.decoder.bind(css).join(), contains('font:'));
}
