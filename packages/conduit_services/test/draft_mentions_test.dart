import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/draft_mentions.dart';
import 'package:test/test.dart';

/// The rule of what still stands in a draft's text, which the Mac has, too.
void main() {
  final file = jsonDecode(
    File('../conduit_core/test/fixtures/draft_mentions.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final row in file['cases'] as List) {
    final {
      'name': String name,
      'text': String text,
      'mentions': List<dynamic> mentions,
      'stands': List<dynamic> stands,
    } = row as Map<String, dynamic>;
    test(name, () {
      final given = [
        for (final json in mentions)
          ComposerMentionDto.fromJson(json as Map<String, dynamic>),
      ];
      check(DraftMentions.standing(text, given))
          .deepEquals([for (final at in stands) given[at as int]]);
    });
  }
}
