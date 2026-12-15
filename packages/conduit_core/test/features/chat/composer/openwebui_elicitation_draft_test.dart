import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/openwebui_elicitation_draft.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:test/test.dart';

OpenWebUiElicitation _form() => parseOpenWebUiElicitation(<String, dynamic>{
  'mode': 'form',
  'message': 'Book a berth',
  'server_name': 'Harbour Desk',
  'requestedSchema': <String, dynamic>{
    'type': 'object',
    'properties': <String, dynamic>{
      'vessel': {'type': 'string', 'title': 'Vessel'},
      'note': {'type': 'string', 'default': 'Late arrival'},
      // A whole number as JSON may carry it.
      'crew': {'type': 'integer', 'default': 2.0, 'minimum': 1},
      'draught': {'type': 'number'},
      'pilot': {'type': 'boolean', 'default': false},
      'berth': {
        'type': 'string',
        'enum': ['n', 's'],
        'default': 's',
      },
      'extras': {
        'type': 'array',
        'items': {
          'enum': ['fuel', 'water', 'power'],
        },
      },
    },
    'required': ['vessel'],
  },
})!;

void main() {
  test('starts from the server\'s defaults', () {
    final draft = OpenWebUiElicitationDraft(_form());
    check(draft.text('vessel')).equals('');
    check(draft.text('note')).equals('Late arrival');
    check(draft.text('crew')).equals('2');
    check(draft.boolean('pilot')).equals(false);
    check(draft.choices('berth')).deepEquals([1]);
    check(draft.choices('extras')).isEmpty();

    draft.type('vessel', 'Kite');
    check(draft.check().answer?['content'] as Map<String, dynamic>?)
        .isNotNull()
        .deepEquals({
          'vessel': 'Kite',
          'note': 'Late arrival',
          'crew': 2,
          'pilot': false,
          'berth': 's',
        });
  });

  test('picking again lets a choice or a Yes go, and several choices '
      'toggle each', () {
    final draft = OpenWebUiElicitationDraft(_form())
      ..pickBoolean('pilot', true)
      ..pick('berth', 0)
      ..pick('extras', 2)
      ..pick('extras', 0);
    check(draft.boolean('pilot')).equals(true);
    check(draft.choices('berth')).deepEquals([0]);
    check(draft.choices('extras')).deepEquals([0, 2]);

    draft
      ..pickBoolean('pilot', true)
      ..pick('berth', 0)
      ..pick('extras', 0);
    check(draft.boolean('pilot')).isNull();
    check(draft.choices('berth')).isEmpty();
    check(draft.choices('extras')).deepEquals([2]);
  });

  test('sends what the web form sends: a field never set is left out, words '
      'typed or given a default go as they read, an emptied number is left '
      'out, and a list let go goes empty', () {
    final draft = OpenWebUiElicitationDraft(_form())
      ..type('vessel', 'Kite')
      ..type('note', '')
      ..type('crew', '')
      ..pick('extras', 1)
      ..pick('extras', 1);
    check(draft.check().answer).isNotNull().deepEquals({
      'action': 'accept',
      'content': {
        'vessel': 'Kite',
        'note': '',
        'pilot': false,
        'berth': 's',
        'extras': <Object?>[],
      },
    });
  });

  test('names the first field that fails', () {
    final draft = OpenWebUiElicitationDraft(_form())..type('crew', '0');
    check(draft.check().invalidField).equals('vessel');
    draft.type('vessel', 'Kite');
    check(draft.check().invalidField).equals('crew');
    check(draft.title('crew')).equals('crew');
    check(draft.title('vessel')).equals('Vessel');
  });

  // The rule the native iPhone card copies (`ElicitationDraft.swift`), whose
  // tests read the same cases: what Submit sends, what its date picker
  // writes, and which server defaults the picker can show.
  group('the shared form cases hold', () {
    final file = jsonDecode(
      File('test/fixtures/transcript/elicitation_draft.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;

    OpenWebUiElicitationFormat format(Object? name) => switch (name) {
      'date' => OpenWebUiElicitationFormat.date,
      'dateTime' => OpenWebUiElicitationFormat.dateTime,
      'email' => OpenWebUiElicitationFormat.email,
      'uri' => OpenWebUiElicitationFormat.uri,
      _ => OpenWebUiElicitationFormat.none,
    };

    /// A field as the protocol describes it, as the core holds it.
    OpenWebUiElicitationField field(Map<String, dynamic> raw) {
      final kind = OpenWebUiElicitationFieldKind.values.byName(
        raw['kind'] as String,
      );
      final options = <OpenWebUiElicitationOption>[
        for (final label
            in (raw['options'] as List? ?? const []).cast<String>())
          OpenWebUiElicitationOption(value: label, label: label),
      ];
      final chosen = (raw['defaultChoices'] as List? ?? const []).cast<int>();
      final text = raw['defaultText'] as String?;
      return OpenWebUiElicitationField(
        name: raw['name'] as String,
        title: raw['name'] as String,
        description: '',
        required: false,
        kind: kind,
        format: format(raw['format']),
        options: options,
        defaultValue: switch (kind) {
          OpenWebUiElicitationFieldKind.text => text,
          OpenWebUiElicitationFieldKind.number =>
            text == null ? null : num.parse(text),
          OpenWebUiElicitationFieldKind.boolean => raw['defaultBoolean'],
          OpenWebUiElicitationFieldKind.choice =>
            chosen.isEmpty ? null : options[chosen.first].value,
          OpenWebUiElicitationFieldKind.choices =>
            chosen.isEmpty ? null : [for (final i in chosen) options[i].value],
        },
      );
    }

    OpenWebUiElicitation form(List<OpenWebUiElicitationField> fields) =>
        OpenWebUiElicitation(
          serverName: 'harbour',
          message: '',
          fields: fields,
          supported: true,
        );

    bool accepts(String formatName, String text) =>
        checkOpenWebUiElicitation(
          form([
            OpenWebUiElicitationField(
              name: 'when',
              title: 'When',
              description: '',
              required: true,
              kind: OpenWebUiElicitationFieldKind.text,
              format: format(formatName),
            ),
          ]),
          [OpenWebUiElicitationValue(name: 'when', text: text)],
        ).answer !=
        null;

    test('drafts', () {
      final drafts = (file['drafts'] as List).cast<Map<String, dynamic>>();
      check(drafts).length.equals(7);
      for (final testCase in drafts) {
        final draft = OpenWebUiElicitationDraft(
          form([
            for (final raw
                in (testCase['fields'] as List).cast<Map<String, dynamic>>())
              field(raw),
          ]),
        );
        for (final step
            in (testCase['steps'] as List).cast<Map<String, dynamic>>()) {
          final name = step['field'] as String;
          switch (step['do']) {
            case 'type':
              draft.type(name, step['text'] as String);
            case 'clear':
              draft.clear(name);
            case 'pickBoolean':
              draft.pickBoolean(name, step['value'] as bool);
            case 'pick':
              draft.pick(name, step['index'] as int);
            default:
              fail('${testCase['name']}: unknown step');
          }
        }
        check(because: testCase['name'] as String, <Map<String, Object?>>[
          for (final value in draft.values())
            <String, Object?>{
              'name': value.name,
              if (value.text != null) 'text': value.text,
              if (value.boolean != null) 'boolean': value.boolean,
              if (value.choices != null) 'choices': value.choices,
            },
        ]).deepEquals(testCase['values'] as List);
      }
    });

    test('what the date picker writes passes the check', () {
      final dates = (file['dates'] as List).cast<Map<String, dynamic>>();
      check(dates).length.equals(8);
      for (final testCase in dates) {
        check(
          because: testCase['name'] as String,
          accepts(testCase['format'] as String, testCase['sent'] as String),
        ).isTrue();
      }
    });

    test('the picker shows exactly the defaults the check takes', () {
      final defaults = (file['defaults'] as List).cast<Map<String, dynamic>>();
      check(defaults).length.equals(14);
      for (final testCase in defaults) {
        check(
          because: testCase['name'] as String,
          accepts(testCase['format'] as String, testCase['text'] as String),
        ).equals(testCase['shows'] != null);
      }
    });
  });
}
