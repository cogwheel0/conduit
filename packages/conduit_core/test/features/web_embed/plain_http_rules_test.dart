import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:test/test.dart';

/// Tries the rules of `test/fixtures/web_embed/plain_http.json` as WebKit does: the
/// last one that takes an address decides. What loads is what macOS and iOS let
/// through by themselves, tried for each address.
const _site = 'https://frames.example/map';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/web_embed/plain_http.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final rules = (fixture['rules'] as List).cast<Map<String, dynamic>>();

  /// Whether [address] loads by [rules], asked for by the page itself or by a
  /// frame in it at [from].
  bool loads(String address, {List<Map<String, dynamic>>? by, String? from}) {
    var loads = true;
    for (final rule in by ?? rules) {
      final trigger = rule['trigger'] as Map;
      bool takes(Object? filter, String address) =>
          RegExp(filter! as String, caseSensitive: false).hasMatch(address);
      if (trigger['if-frame-url'] case final List<Object?> sites) {
        if (from == null || !sites.any((site) => takes(site, from))) continue;
      }
      if (takes(trigger['url-filter'], address)) {
        loads = (rule['action'] as Map)['type'] != 'block';
      }
    }
    return loads;
  }

  test('the core has the rules of the fixture', () {
    check(jsonDecode(jsonEncode(plainHttpRules())) as List).deepEquals(rules);
  });

  for (final (what, from, address, expected) in [
    ('its own host', null, 'https://tides.example/a', true),
    ('the same by plain http', null, 'http://tides.example/a', false),
    ('the same by a plain socket', null, 'ws://tides.example/a', false),
    ('one below a declared one', null, 'https://a.pier.example/', true),
    ('the same by plain http', null, 'http://a.pier.example/', false),
    ('another host', null, 'https://elsewhere.example/', false),
    ('a declared one at home', null, 'http://192.168.0.7:8080/a', true),
    ('a declared name at home', null, 'http://quay.local/a', true),
    // What is not declared stays out, also where plain http may go.
    ('another one at home', null, 'http://192.168.0.8/', false),
    ('this device', null, 'http://localhost/', false),
    ('any site, in a frame of one', _site, 'https://elsewhere.example/', true),
    ('the same by plain http', _site, 'http://elsewhere.example/', false),
    ('one at home, in such a frame', _site, 'http://192.168.0.8/', true),
  ]) {
    test('a held page and $what: $address ${expected ? 'loads' : 'not'}', () {
      final held = webViewHostRulesWithoutPlainHttp(
        hosts: const [
          'http://tides.example',
          'https://tides.example',
          'https://*.pier.example',
          'http://192.168.0.7:8080',
          'http://quay.local',
        ],
        frameHosts: const ['https://frames.example'],
      );
      check(loads(address, by: held, from: from)).equals(expected);
    });
  }

  for (final (key, expected) in [('loads', true), ('blocked', false)]) {
    for (final address in (fixture[key] as List).cast<String>()) {
      test('$address ${expected ? 'loads' : 'is blocked'}', () {
        check(loads(address)).equals(expected);
        check(loads(address.replaceFirst('http', 'ws'))).equals(expected);
        check(loads(address.replaceFirst('http', 'https'))).isTrue();
      });
    }
  }
}
