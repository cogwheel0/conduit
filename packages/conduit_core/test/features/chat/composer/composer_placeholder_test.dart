import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/composer/composer_placeholder.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/composer_placeholder.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  test('composer placeholder name respects grapheme boundaries', () {
    expect(kChatComposerPlaceholderMaxNameLength, fixture['maxGraphemes']);
    for (final item
        in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
      String? read(String field) {
        final units = item['${field}Utf16'] as List?;
        return units == null
            ? item[field] as String?
            : String.fromCharCodes(units.cast<int>());
      }

      expect(
        composerPlaceholderName(read('input')),
        read('expected'),
        reason: item.toString(),
      );
    }
  });
}
