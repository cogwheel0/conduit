import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:test/test.dart';

void main() {
  const typed = 'http://b\u00fccher.example:8080/base';
  const network = 'http://xn--bcher-kva.example:8080/base';

  test('a typed international name is written as lookups need it', () {
    for (final (address, expected) in [
      (typed, network),
      ('http://B\u00dcCHER.example:8080/base', network),
      ('https://stra\u00dfe.example', 'https://xn--strae-oqa.example'),
      ('https://b\u00fccher.example.', 'https://xn--bcher-kva.example.'),
      ('https://\u4f8b\u3048.example', 'https://xn--r8jz45g.example'),
    ]) {
      check(because: address, networkAddress(address)).equals(expected);
    }
  });

  test('any other address stays byte for byte', () {
    // Every character another one: the encoder's worst case.
    String label(int length) =>
        String.fromCharCodes([for (var i = 0; i < length; i++) 0x4e00 + i]);
    check(networkAddress('http://${label(63)}.example'))
        .startsWith('http://xn--');
    for (final address in [
      'HTTPS://NAS.Example:443/',
      'http://nas.example./a%20b?q=\u00fc',
      'http://10.77.5',
      'http://[fe80::1%25en0]:9119',
      'http://b%C3%BCcher.example',
      'http://b\u00fc%2Fevil.example',
      'http://b\u00fc%ff.example',
      // A browser reads these as another name: full-width letters, two kinds
      // of ideographic full stop, accents and marks typed on their own, a
      // ligature, a Kelvin sign, a soft hyphen.
      'http://\uff4e\uff41\uff53.example',
      'http://nas\u3002example.com',
      'http://nas\uff61example.com',
      'http://bu\u0308cher.example',
      'http://\u304b\u3099.example',
      'http://\ufb01les.example',
      'http://nas\u212a.example',
      'http://b\u00fc\u00adcher.example',
      // Too long for DNS: not encoded.
      'http://${label(64)}.example',
      'http://${label(20000)}.example',
      '\u00fc',
      '',
    ]) {
      check(
        because: address.length > 80 ? '${address.length} long' : address,
        networkAddress(address),
      ).equals(address);
    }
    check(tailscaleHostKey('${label(20000)}.example')).contains('%');
  });

  test('every backend converts an address that was typed, never the saved one '
      'its form was filled with', () {
    HermesConfig hermes(String saved) => buildHermesConnectionDraft(
      HermesConfig(baseUrl: saved),
      const HermesConnectionForm(url: ' $typed '),
    ).config;
    DirectConnectionProfile direct(String saved) => DirectConnectionProfile(
      id: 'direct',
      name: 'Demo',
      adapterKey: 'openai',
      baseUrl: saved,
      apiKey: 'synthetic-key',
    );
    for (final (saved, expected) in [
      ('http://old.example', network),
      (typed, typed),
    ]) {
      check({
        'Open WebUI': formatServerAddressInput(typed, saved: saved),
        'Direct': normalizeDirectBaseUrl(typed, direct(saved)),
        'Hermes': hermes(saved).baseUrl,
      }.entries.where((entry) => entry.value != expected)).isEmpty();
    }
    check(LibreChatServer.normalizeBaseUrl(typed)).equals(network);
    // A saved LibreChat address, which is escaped, is read as it is.
    const escaped = 'http://b%C3%BCcher.example:8080/base';
    check(LibreChatServer.fromJson({'baseUrl': escaped})?.baseUrl)
        .equals(escaped);
  });

  test('a connection has moved when the address typed names another server', () {
    final file = File('test/fixtures/connection_moved.json');
    final cases = (jsonDecode(file.readAsStringSync()) as Map)['cases'] as List;
    for (final row in cases.cast<Map<String, dynamic>>()) {
      final name = row['name'] as String;
      final saved = row['saved'] as String;
      final typed = row['typed'] as String;
      final moved = row['moved'] as bool;
      final profile = DirectConnectionProfile(
        id: 'direct',
        name: 'Demo',
        adapterKey: 'openai',
        baseUrl: saved,
      );
      check(because: name, {
        'Hermes': hermesServerChanged(saved, typed),
        'Direct': directConnectionOriginChanged(
          savedProfile: profile,
          baseUrl: typed,
        ),
        'Direct, saved': !sameNetworkOrigin(
          profile.origin,
          DirectConnectionProfile.originOf(networkAddress(typed, saved: saved)),
        ),
      }).deepEquals({'Hermes': moved, 'Direct': moved, 'Direct, saved': moved});
    }
  });

  test('plain http agreed to for the typed address holds for the converted '
      'one, and for no other', () {
    HermesConfig draft(String agreedFor) => buildHermesConnectionDraft(
      const HermesConfig(),
      HermesConnectionForm(
        url: typed,
        plainHttpConsentOrigin: HermesConfig.plainHttpOrigin(agreedFor),
      ),
    ).config;
    check(draft(typed).mayUsePlainHttp).isTrue();
    check(draft('http://other.example:8080').mayUsePlainHttp).isFalse();
  });

  test('a connection saved with an international name keeps its identity and '
      'its consent to plain http', () {
    const saved = 'http://b%c3%bccher.example:8080';
    check(HermesConfig.connectionEndpoint(typed)).equals('$saved/base');
    check(
      const HermesConfig(baseUrl: typed, plainHttpConsentOrigin: saved)
          .mayUsePlainHttp,
    ).isTrue();
    // The same server, in the form lookups need.
    check(
      HermesConfig(baseUrl: network, plainHttpConsentOrigin: saved)
          .mayUsePlainHttp,
    ).isTrue();
  });

  test('a form refuses an address too long once converted, as the save '
      'does', () {
    final path = 'a' * (2048 - 'http://b\u00fccher.example/'.length);
    check(
      validateHermesConnectionForm(
        const HermesConfig(),
        HermesConnectionForm(
          url: 'http://b\u00fccher.example/$path',
          mode: HermesBackendMode.desktopGateway,
        ),
      ),
    ).equals(HermesConnectionValidationIssue.invalidUrl);
  });

  test('a redirect to https is followed however it spells the host', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response
        ..statusCode = 301
        ..headers.set('location', 'https://b%C3%BCcher.example/health')
        ..close();
    });
    final url = await IOOverrides.runZoned(
      () => upgradeSchemeLessServerUrl(
        'http://xn--bcher-kva.example:${server.port}',
      ),
      socketStartConnect: (_, port, {sourceAddress, sourcePort = 0}) =>
          Zone.root.run(
            () => Socket.startConnect(InternetAddress.loopbackIPv4, port),
          ),
    );
    check(url).equals('https://xn--bcher-kva.example');
  });
}
