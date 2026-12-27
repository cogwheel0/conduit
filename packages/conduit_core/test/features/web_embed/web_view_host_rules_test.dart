import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:test/test.dart';

/// Runs `test/fixtures/web_embed/host_rules.json`, and tries the rules as
/// WebKit does: the last one that takes an address decides.
void main() {
  final fixture = jsonDecode(
    File('test/fixtures/web_embed/host_rules.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final testCase
      in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    test(testCase['name'], () {
      final rules = webViewHostRules(
        hosts: (testCase['hosts'] as List).cast(),
        frameHosts: (testCase['frameHosts'] as List).cast(),
      );
      check(jsonDecode(jsonEncode(rules)) as List)
          .deepEquals(testCase['rules'] as List);
    });
  }

  test('a frame shows its own documents, and no empty page in their place', () {
    for (final item in (fixture['ownDocuments'] as List)) {
      final {'address': String address, 'own': bool own} =
          item as Map<String, dynamic>;
      check(
        because: address,
        isOwnFrameDocument(Uri.parse(address)),
      ).equals(own);
    }
  });

  test('a neighbour of a declared host is not let through', () {
    final rules = webViewHostRules(
      hosts: ['https://tides.example', 'https://*.pier.example'],
    );
    bool loads(String address) =>
        rules
            .where(
              (rule) => RegExp(
                rule['trigger']!['url-filter']! as String,
                caseSensitive: false,
              ).hasMatch(address),
            )
            .lastOrNull?['action']?['type'] !=
        'block';
    for (final (address, expected) in [
      ('https://tides.example/', true),
      ('wss://tides.example/live', true),
      ('https://a.b.pier.example/x', true),
      ('data:,x', true),
      ('blob:https://app.invalid/1', true),
      ('https://tides.example.evil.example/', false),
      ('https://tidesxexample/', false),
      ('https://tides.example:8443/', false),
      ('https://evil.example/https://tides.example/', false),
      ('https://tides.example@evil.example/', false),
      ('https://pier.example/', false),
      ('https://evil.example/.pier.example/', false),
    ]) {
      check(because: address, loads(address)).equals(expected);
    }
  });

  test('only a frame at a declared site is let load from elsewhere', () {
    final rule = webViewHostRules(
      frameHosts: ['https://map.example', 'https://*.chart.example'],
    ).last;
    check(rule['action'])
        .isNotNull()
        .deepEquals({'type': 'ignore-previous-rules'});
    final sites = (rule['trigger']!['if-frame-url']! as List<String>).map(
      (site) => RegExp(site, caseSensitive: false),
    );
    for (final (address, free) in [
      ('https://map.example/', true),
      ('https://a.chart.example/x', true),
      // The app's page, frames it writes, and one whose page is on its way.
      ('about:srcdoc', false),
      ('about:blank', false),
      ('blob:null/1', false),
      ('data:text/html,https://map.example/', false),
      ('https://mcp-app-1a2b.invalid/index.html', false),
      ('https://map.example.evil.example/', false),
      ('https://evil.example/https://map.example/', false),
    ]) {
      check(
        because: address,
        sites.any((site) => site.hasMatch(address)),
      ).equals(free);
    }
  });
}
