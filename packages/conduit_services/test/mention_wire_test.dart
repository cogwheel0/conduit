import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

/// How a message with mentions goes out, which the Mac knows, too: it looks for its own
/// among the server's.
void main() {
  final file =
      jsonDecode(
            File('../conduit_core/test/fixtures/mention_wire.json')
                .readAsStringSync(),
          )
          as Map<String, dynamic>;
  for (final row in file['cases'] as List) {
    final {
      'name': String name,
      'text': String text,
      'mentions': List<dynamic> mentions,
      'wire': String wire,
    } = row as Map<String, dynamic>;
    test(name, () {
      check(
        composerWireText(text, [
          for (final json in mentions)
            ComposerMentionDto.fromJson(json as Map<String, dynamic>),
        ], model: null),
      ).equals(wire);
    });
  }
}
