import 'package:checks/checks.dart';
import 'package:conduit_core/database/mappers/answer_edit.dart';
import 'package:test/test.dart';

void main() {
  group('withEditedAnswerText', () {
    test('a plain answer takes the new text, keeping its reasoning', () {
      final edited = withEditedAnswerText(<String, dynamic>{
        'id': 'a1',
        'role': 'assistant',
        'content':
            '<details type="reasoning" done="true">\nWeighing it.\n</details>\n'
            'Tuesday works.',
        'model': 'm',
      }, 'Wednesday works better.');

      check(edited).isNotNull().deepEquals(<String, dynamic>{
        'id': 'a1',
        'role': 'assistant',
        'content':
            '<details type="reasoning" done="true">\nWeighing it.\n</details>\n'
            'Wednesday works better.',
        'model': 'm',
      });
    });

    test('an answer with one message in its output has that message '
        'rewritten, its other items kept', () {
      final reasoning = <String, dynamic>{
        'type': 'reasoning',
        'content': <Map<String, dynamic>>[
          {'type': 'output_text', 'text': 'Checking the calendar.'},
        ],
      };
      final edited = withEditedAnswerText(<String, dynamic>{
        'role': 'assistant',
        'content': 'Tuesday works.',
        'output': <Object?>[
          reasoning,
          <String, dynamic>{
            'type': 'message',
            'id': 'msg_1',
            'status': 'completed',
            'role': 'assistant',
            'content': <Map<String, dynamic>>[
              {'type': 'output_text', 'text': 'Tuesday works.'},
            ],
          },
        ],
      }, 'Wednesday works better.');

      check(edited).isNotNull().deepEquals(<String, dynamic>{
        'role': 'assistant',
        'content': 'Wednesday works better.',
        'output': <Object?>[
          reasoning,
          <String, dynamic>{
            'type': 'message',
            'id': 'msg_1',
            'status': 'completed',
            'role': 'assistant',
            'content': <Map<String, dynamic>>[
              {'type': 'output_text', 'text': 'Wednesday works better.'},
            ],
          },
        ],
      });
    });

    test('an output with no message gains one', () {
      final edited = withEditedAnswerText(<String, dynamic>{
        'role': 'assistant',
        'content': '',
        'output': <Object?>[
          <String, dynamic>{'type': 'reasoning', 'content': <Object?>[]},
        ],
      }, 'Added by hand.');

      check(edited!['output'] as List).deepEquals(<Object?>[
        <String, dynamic>{'type': 'reasoning', 'content': <Object?>[]},
        <String, dynamic>{
          'type': 'message',
          'role': 'assistant',
          'status': 'completed',
          'content': <Map<String, dynamic>>[
            {'type': 'output_text', 'text': 'Added by hand.'},
          ],
        },
      ]);
      check(edited['content']).equals('Added by hand.');
    });

    test('an answer whose text is split around tool calls is not edited as '
        'one text', () {
      Map<String, dynamic> text(String t) => <String, dynamic>{
        'type': 'message',
        'content': <Map<String, dynamic>>[
          {'type': 'output_text', 'text': t},
        ],
      };
      check(
        withEditedAnswerText(<String, dynamic>{
          'role': 'assistant',
          'content': 'Looking. Found it.',
          'output': <Object?>[
            text('Looking.'),
            <String, dynamic>{'type': 'function_call', 'name': 'search'},
            text('Found it.'),
          ],
        }, 'Anything'),
      ).isNull();
    });

    test('a <details> written as an example in code is the text, not a '
        'section kept', () {
      const example =
          'Use this:\n```html\n<details><summary>More</summary>Body</details>\n'
          '```\nor this:\n~~~\n<details><summary>A</summary>B</details>\n~~~\n'
          'or indented:\n\n    <details><summary>C</summary>D</details>\n\n'
          'and `<details></details>` inline.';
      final edited = withEditedAnswerText(<String, dynamic>{
        'role': 'assistant',
        'content':
            '<details type="reasoning" done="true">\nThinking.\n</details>\n'
            '$example',
      }, example);

      check(edited!['content']).equals(
        '<details type="reasoning" done="true">\nThinking.\n</details>\n'
        '$example',
      );
    });
  });

  group('editableAnswerText', () {
    test("keeps its first line's indentation, dropping blank lines around", () {
      const reasoning =
          '<details type="reasoning" done="true">\nWeighing it.\n</details>';
      check(
        editableAnswerText(<String, dynamic>{
          'id': 'a1',
          'role': 'assistant',
          'content': '$reasoning\n\n    let x = 1;\n\nThen words.\n',
        }),
      ).equals('    let x = 1;\n\nThen words.');
    });

    const stored =
        r'Total is $5, see [1]. Tags like <b>this</b> stay, and \* too.';

    test("is the answer's words as stored, which save back unchanged", () {
      const reasoning =
          '<details type="reasoning" done="true">\n<summary>Thought</summary>\n'
          'Weighing it.\n</details>';
      final message = <String, dynamic>{
        'role': 'assistant',
        'content': '$reasoning\n$stored',
        'sources': <Object?>[
          <String, dynamic>{
            'source': <String, dynamic>{'name': 'kiln.pdf'},
          },
        ],
      };

      final text = editableAnswerText(message);

      check(text).equals(stored);
      check(withEditedAnswerText(message, text!)!['content'])
          .equals(message['content']);
    });

    test('of an answer with an output is its message item, as stored', () {
      final message = <String, dynamic>{
        'role': 'assistant',
        'content': 'derived',
        'output': <Object?>[
          <String, dynamic>{'type': 'reasoning', 'content': <Object?>[]},
          <String, dynamic>{
            'type': 'message',
            'content': <Object?>[
              <String, dynamic>{'type': 'output_text', 'text': stored},
            ],
          },
        ],
      };

      final text = editableAnswerText(message);

      check(text).equals(stored);
      final saved = withEditedAnswerText(message, text!)!;
      check(saved['output']).isA<List>().deepEquals(message['output'] as List);
    });

    test('of an answer kept as a list of parts is its text parts', () {
      check(
        editableAnswerText(<String, dynamic>{
          'role': 'assistant',
          'content': <Object?>[
            <String, dynamic>{'type': 'text', 'text': 'About \$5 '},
            <String, dynamic>{'type': 'image_url', 'image_url': 'x'},
            <String, dynamic>{'type': 'text', 'text': 'a packet [1].'},
          ],
        }),
      ).equals(r'About $5 a packet [1].');
    });

    test('is none for words split around tool calls', () {
      Map<String, dynamic> words(String t) => <String, dynamic>{
        'type': 'message',
        'content': <Object?>[
          <String, dynamic>{'type': 'output_text', 'text': t},
        ],
      };
      check(
        editableAnswerText(<String, dynamic>{
          'role': 'assistant',
          'output': <Object?>[
            words('Looking.'),
            <String, dynamic>{'type': 'function_call'},
            words('Found.'),
          ],
        }),
      ).isNull();
    });
  });
}
