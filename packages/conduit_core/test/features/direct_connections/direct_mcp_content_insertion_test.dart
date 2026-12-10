import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_mcp_content_insertion.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_mcp_content_load_session.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_content.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_client.dart';
import 'package:test/test.dart';

void main() {
  sharedCases();

  group('insertContentAtSelection', () {
    test('puts the content at a collapsed caret and moves past it', () {
      final result = insertContentAtSelection(
        'Hello world',
        selectionStart: 5,
        selectionEnd: 5,
        content: ',',
      );

      check(result.text).equals('Hello, world');
      check(result.caret).equals(6);
    });

    test('replaces the selected range', () {
      final result = insertContentAtSelection(
        'Hello world',
        selectionStart: 6,
        selectionEnd: 11,
        content: 'MCP',
      );

      check(result.text).equals('Hello MCP');
      check(result.caret).equals(9);
    });

    test('appends when the field has no valid selection', () {
      for (final selection in [
        (null, null),
        (-1, -1),
        (1, null),
        (null, 1),
        (1, -1),
        (-1, 1),
      ]) {
        final result = insertContentAtSelection(
          'abc',
          selectionStart: selection.$1,
          selectionEnd: selection.$2,
          content: 'X',
        );
        check(because: '$selection', result.text).equals('abcX');
        check(result.caret).equals(4);
      }
    });

    test('clamps offsets past the end of the text', () {
      final result = insertContentAtSelection(
        'abc',
        selectionStart: 9,
        selectionEnd: 12,
        content: 'X',
      );

      check(result.text).equals('abcX');
      check(result.caret).equals(4);
    });

    test('never lets the end fall before the start', () {
      final result = insertContentAtSelection(
        'abcdef',
        selectionStart: 4,
        selectionEnd: 2,
        content: 'X',
      );

      check(result.text).equals('abcdXef');
    });

    test('handles an empty field', () {
      final result = insertContentAtSelection(
        '',
        selectionStart: 0,
        selectionEnd: 0,
        content: 'hi',
      );

      check(result.text).equals('hi');
      check(result.caret).equals(2);
    });
  });

  group('directMcpInsertionFitsComposer', () {
    test('counts the whole text after the insertion, in bytes', () {
      final existing = 'a' * (kDirectMcpMaxInsertionBytes - 4);

      check(
        directMcpInsertionFitsComposer(
          existing,
          selectionStart: existing.length,
          selectionEnd: existing.length,
          content: 'abcd',
        ),
      ).isTrue();
      check(
        directMcpInsertionFitsComposer(
          existing,
          selectionStart: existing.length,
          selectionEnd: existing.length,
          content: 'abcde',
        ),
      ).isFalse();
    });

    test('a replaced selection frees its space', () {
      final existing = 'a' * kDirectMcpMaxInsertionBytes;

      check(
        directMcpInsertionFitsComposer(
          existing,
          selectionStart: 0,
          selectionEnd: 10,
          content: 'b' * 10,
        ),
      ).isTrue();
    });

    test('multi-byte characters count their UTF-8 bytes', () {
      check(
        directMcpInsertionFitsComposer(
          '',
          selectionStart: 0,
          selectionEnd: 0,
          content: 'あ' * (kDirectMcpMaxInsertionBytes ~/ 3 + 1),
        ),
      ).isFalse();
    });
  });
}

/// The cases every UI that copies these rules runs too
/// (`test/fixtures/direct_mcp_content/insertion.json`).
void sharedCases() {
  final file = jsonDecode(
    File('test/fixtures/direct_mcp_content/insertion.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  List<Map<String, dynamic>> cases(String key) =>
      (file[key] as List).cast<Map<String, dynamic>>();
  String text(Object? value) => value is Map
      ? (value['repeat'] as String) * (value['count'] as int)
      : value as String;

  group('shared cases', () {
    test('the limits are the core\'s', () {
      final limits = file['limits'] as Map<String, dynamic>;
      check(limits['insertionBytes']).equals(kDirectMcpMaxInsertionBytes);
      check(limits['argumentBytes'])
          .equals(kDirectMcpMaxPromptArgumentValueBytes);
    });

    test('the insertion text', () {
      final roles = (file['roles'] as Map).cast<String, String>();
      for (final testCase in cases('insertion')) {
        final messages = (testCase['messages'] as List)
            .cast<Map<String, dynamic>>();
        final heading = testCase['heading'] as String;
        final inserted = testCase['prompt'] as bool
            ? formatDirectMcpPromptInsertion(
                heading: heading,
                preview: DirectMcpPromptPreview(
                  messages: [
                    for (final message in messages)
                      DirectMcpPromptMessage(
                        role: message['role'] as String,
                        text: message['text'] as String,
                      ),
                  ],
                ),
                roleLabel: (role) => switch (role) {
                  'system' => roles['system']!,
                  'assistant' => roles['assistant']!,
                  _ => roles['user']!,
                },
              )
            : formatDirectMcpResourceInsertion(
                heading: heading,
                preview: DirectMcpResourcePreview(
                  text: messages.single['text'] as String,
                ),
              );
        check(
          because: testCase['name'] as String,
          inserted,
        ).equals(testCase['expect'] as String);
      }
    });

    test('where it lands', () {
      for (final testCase in cases('atSelection')) {
        final result = insertContentAtSelection(
          testCase['text'] as String,
          selectionStart: testCase['start'] as int?,
          selectionEnd: testCase['end'] as int?,
          content: testCase['content'] as String,
        );
        final expect = testCase['expect'] as Map<String, dynamic>;
        check(because: testCase['name'] as String, (
          result.text,
          result.caret,
        )).equals((expect['text'] as String, expect['caret'] as int));
      }
    });

    test('the byte limits', () {
      for (final testCase in cases('fits')) {
        check(
          because: testCase['name'] as String,
          directMcpInsertionFitsComposer(
            text(testCase['text']),
            selectionStart: testCase['start'] as int?,
            selectionEnd: testCase['end'] as int?,
            content: testCase['content'] as String,
          ),
        ).equals(testCase['expect'] as bool);
      }
      for (final testCase in cases('insertionTooLarge')) {
        check(
          because: testCase['name'] as String,
          directMcpInsertionTooLarge(text(testCase['text'])),
        ).equals(testCase['expect'] as bool);
      }
      for (final testCase in cases('argumentTooLarge')) {
        check(
          because: testCase['name'] as String,
          directMcpArgumentValueTooLarge(text(testCase['text'])),
        ).equals(testCase['expect'] as bool);
      }
    });

    test('the search filter', () {
      for (final testCase in cases('filter')) {
        final prompts = [
          for (final prompt
              in (testCase['prompts'] as List).cast<Map<String, dynamic>>())
            DirectMcpPromptSummary(
              name: prompt['name'] as String,
              displayName: prompt['displayName'] as String,
              description: prompt['description'] as String,
              arguments: const [],
              inventoryIdentity: '',
            ),
        ];
        final resources = [
          for (final resource
              in (testCase['resources'] as List).cast<Map<String, dynamic>>())
            DirectMcpResourceSummary(
              uri: resource['uri'] as String,
              displayName: resource['displayName'] as String,
              description: resource['description'] as String,
              mimeType: null,
              inventoryIdentity: '',
            ),
        ];
        final query = testCase['query'] as String;
        check(because: testCase['name'] as String, [
          for (final prompt in filterDirectMcpPrompts(prompts, query))
            prompts.indexOf(prompt),
        ]).deepEquals((testCase['expectPrompts'] as List).cast<int>());
        check(because: testCase['name'] as String, [
          for (final resource in filterDirectMcpResources(resources, query))
            resources.indexOf(resource),
        ]).deepEquals((testCase['expectResources'] as List).cast<int>());
      }
    });
  });
}
