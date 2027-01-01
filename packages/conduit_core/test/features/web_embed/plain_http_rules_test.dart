import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:test/test.dart';

/// Tries the rules of `test/fixtures/web_embed/plain_http.json` as WebKit does: the
/// last one that takes an address decides. What loads is what macOS and iOS let
/// through by themselves, tried for each address.
void main() {
  final fixture = jsonDecode(
    File('test/fixtures/web_embed/plain_http.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final rules = (fixture['rules'] as List).cast<Map<String, dynamic>>();

  bool loads(String address) {
    var loads = true;
    for (final rule in rules) {
      final filter = (rule['trigger'] as Map)['url-filter'] as String;
      if (RegExp(filter, caseSensitive: false).hasMatch(address)) {
        loads = (rule['action'] as Map)['type'] != 'block';
      }
    }
    return loads;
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
