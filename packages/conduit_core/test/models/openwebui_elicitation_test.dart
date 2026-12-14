import 'package:checks/checks.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:test/test.dart';

/// A form as Open WebUI forwards an MCP server's `elicitation/create`.
Map<String, dynamic> _form(
  Map<String, dynamic> properties, {
  List<String> required = const <String>[],
}) => <String, dynamic>{
  'mode': 'form',
  'message': 'Book a berth',
  'server_name': 'Harbour Desk',
  'interaction_id': 'i-1',
  'requestedSchema': <String, dynamic>{
    'type': 'object',
    'properties': properties,
    'required': required,
  },
};

OpenWebUiElicitation _parse(Map<String, dynamic> data) =>
    parseOpenWebUiElicitation(data)!;

void main() {
  test('builds the fields the web form builds, in order', () {
    final form = _parse(
      _form(
        {
          'vessel': {'type': 'string', 'title': 'Vessel', 'maxLength': 20},
          'crew': {'type': 'integer', 'minimum': 1, 'maximum': 12},
          'pilot': {'type': 'boolean', 'default': true},
          'berth': {
            'type': 'string',
            'enum': ['n', 's'],
            'enumNames': ['North', 'South'],
            'default': 's',
          },
          'tide': {
            'type': 'string',
            'oneOf': [
              {'const': 'high', 'title': 'High water'},
              {'const': 'low'},
            ],
          },
          'extras': {
            'type': 'array',
            'items': {
              'anyOf': [
                {'const': 'fuel', 'title': 'Fuel'},
                {'const': 'water', 'title': 'Water'},
              ],
            },
            'default': ['water'],
          },
        },
        required: ['vessel'],
      ),
    );
    check(form.supported).isTrue();
    check(form.interactionId).equals('i-1');
    check(form.fields.map((f) => (f.name, f.kind, f.required)).toList())
        .deepEquals([
          ('vessel', OpenWebUiElicitationFieldKind.text, true),
          ('crew', OpenWebUiElicitationFieldKind.number, false),
          ('pilot', OpenWebUiElicitationFieldKind.boolean, false),
          ('berth', OpenWebUiElicitationFieldKind.choice, false),
          ('tide', OpenWebUiElicitationFieldKind.choice, false),
          ('extras', OpenWebUiElicitationFieldKind.choices, false),
        ]);
    check(form.fields[0].title).equals('Vessel');
    check(form.fields[1].title).equals('crew');
    check(form.fields[1].integer).isTrue();
    check(form.fields[3].options.map((o) => o.label).toList())
        .deepEquals(['North', 'South']);
    check(form.fields[3].defaultChoices).deepEquals([1]);
    check(form.fields[4].options.map((o) => o.label).toList())
        .deepEquals(['High water', 'low']);
    check(form.fields[5].defaultChoices).deepEquals([1]);
  });

  test('a field of a kind the web form cannot draw makes the form '
      'unsupported', () {
    for (final property in <Map<String, dynamic>>[
      {'type': 'object'},
      {
        'type': 'array',
        'items': {'type': 'string'},
      },
      {'title': 'No type'},
    ]) {
      final form = _parse(
        _form({
          'ok': {'type': 'string'},
          'bad': property,
        }),
      );
      check(form.supported).isFalse();
      check(form.fields).isEmpty();
      check(checkOpenWebUiElicitation(form, const []).answer).isNull();
    }
  });

  test('URL mode carries only a web link, never a field', () {
    final form = _parse(<String, dynamic>{
      'mode': 'url',
      'message': 'Sign in',
      'url': 'https://desk.example.test/in',
      'server_name': 'Harbour Desk',
    });
    check(form.url).equals('https://desk.example.test/in');
    check(form.supported).isTrue();
    for (final url in [
      'javascript:alert(1)',
      'https://user:pw@desk.example.test/',
      'file:///etc/hosts',
    ]) {
      final refused = _parse(<String, dynamic>{'mode': 'url', 'url': url});
      check(refused.url).isNull();
      check(refused.supported).isFalse();
    }
  });

  test('server text is bounded', () {
    final form = _parse(
      _form({
        'f': {'type': 'string', 'title': 'T' * 900, 'description': 'D' * 9000},
      })..['message'] = 'M' * 20000,
    );
    check(form.message.length).equals(4000);
    check(form.fields.single.title.length).equals(200);
    check(form.fields.single.description.length).equals(1000);
  });

  test('a default is kept only when it is a short value of the field\'s '
      'kind', () {
    final form = _parse(
      _form({
        'note': {'type': 'string', 'default': 'N' * 4001},
        'name': {'type': 'string', 'default': 'Kite'},
        'crew': {'type': 'integer', 'default': '6'},
        'pilot': {'type': 'boolean', 'default': 'yes'},
        'extras': {
          'type': 'array',
          'items': {
            'enum': ['fuel'],
          },
          'default': List<String>.filled(201, 'fuel'),
        },
      }),
    );
    check(
      form.fields.map((f) => f.defaultValue).toList(),
    ).deepEquals([null, 'Kite', null, null, null]);
  });

  test('a form too large to draw is unsupported: a key too long to send '
      'back, or too many choices in all', () {
    check(
      _parse(
        _form({
          'k' * 201: {'type': 'string'},
        }),
      ).supported,
    ).isFalse();
    check(
      _parse(
        _form({
          'k' * 200: {'type': 'string'},
        }),
      ).supported,
    ).isTrue();
    Map<String, dynamic> choices(int count) => {
      'type': 'string',
      'enum': [for (var i = 0; i < count; i++) 'c$i'],
    };
    check(
      _parse(
        _form({for (var f = 0; f < 5; f++) 'f$f': choices(200)}),
      ).supported,
    ).isTrue();
    check(
      _parse(
        _form({
          for (var f = 0; f < 5; f++) 'f$f': choices(200),
          'one': choices(1),
        }),
      ).supported,
    ).isFalse();
  });

  group('checking the values', () {
    final form = _parse(
      _form(
        {
          'vessel': {'type': 'string', 'minLength': 2, 'maxLength': 5},
          'contact': {'type': 'string', 'format': 'email'},
          'link': {'type': 'string', 'format': 'uri'},
          'day': {'type': 'string', 'format': 'date'},
          'eta': {'type': 'string', 'format': 'date-time'},
          'crew': {'type': 'integer', 'minimum': 1, 'maximum': 12},
          'draft': {'type': 'number'},
          'pilot': {'type': 'boolean'},
          'berth': {
            'type': 'string',
            'enum': ['n', 's'],
          },
          'extras': {
            'type': 'array',
            'minItems': 1,
            'maxItems': 1,
            'items': {
              'enum': ['fuel', 'water'],
            },
          },
        },
        required: ['vessel'],
      ),
    );

    String? invalid(List<OpenWebUiElicitationValue> values) =>
        checkOpenWebUiElicitation(form, [
          const OpenWebUiElicitationValue(name: 'vessel', text: 'Kite'),
          ...values,
        ]).invalidField;

    test('accepts the filled fields and an emptied one, leaving out the '
        'unset ones', () {
      final check0 = checkOpenWebUiElicitation(form, const [
        OpenWebUiElicitationValue(name: 'vessel', text: 'Kite'),
        OpenWebUiElicitationValue(name: 'contact', text: ''),
        OpenWebUiElicitationValue(name: 'crew', text: ' 6 '),
        OpenWebUiElicitationValue(name: 'draft', text: '2.5'),
        OpenWebUiElicitationValue(name: 'pilot', boolean: false),
        OpenWebUiElicitationValue(name: 'berth', choices: [1]),
        OpenWebUiElicitationValue(name: 'extras', choices: [0]),
        OpenWebUiElicitationValue(name: 'unknown', text: 'x'),
      ]);
      check(check0.answer).isNotNull().deepEquals({
        'action': 'accept',
        'content': {
          'vessel': 'Kite',
          'contact': '',
          'crew': 6,
          'draft': 2.5,
          'pilot': false,
          'berth': 's',
          'extras': ['fuel'],
        },
      });
    });

    test('an emptied field is answered empty only where the web form '
        'lets it be', () {
      // Required words and a list under its minimum fail; so does a
      // required list left empty.
      check(
        checkOpenWebUiElicitation(form, const [
          OpenWebUiElicitationValue(name: 'vessel', text: ''),
        ]).invalidField,
      ).equals('vessel');
      check(
        invalid(const [OpenWebUiElicitationValue(name: 'extras', choices: [])]),
      ).equals('extras');
      final lists = _parse(
        _form(
          {
            'crew': {
              'type': 'array',
              'items': {
                'enum': ['ada', 'bo'],
              },
            },
            'cargo': {
              'type': 'array',
              'items': {
                'enum': ['salt', 'tea'],
              },
            },
          },
          required: ['cargo'],
        ),
      );
      check(
        checkOpenWebUiElicitation(lists, const [
          OpenWebUiElicitationValue(name: 'crew', choices: []),
          OpenWebUiElicitationValue(name: 'cargo', choices: [1]),
        ]).answer,
      ).isNotNull().deepEquals({
        'action': 'accept',
        'content': {
          'crew': <Object?>[],
          'cargo': ['tea'],
        },
      });
      check(
        checkOpenWebUiElicitation(lists, const [
          OpenWebUiElicitationValue(name: 'cargo', choices: []),
        ]).invalidField,
      ).equals('cargo');
    });

    test('names the first field that fails', () {
      check(checkOpenWebUiElicitation(form, const []).invalidField)
          .equals('vessel');
      check(
        invalid(const [OpenWebUiElicitationValue(name: 'vessel', text: 'K')]),
      ).equals('vessel');
      check(
        invalid(const [
          OpenWebUiElicitationValue(name: 'contact', text: 'no-at-sign'),
        ]),
      ).equals('contact');
      check(
        invalid(const [OpenWebUiElicitationValue(name: 'link', text: 'quay')]),
      ).equals('link');
      check(
        invalid(const [
          OpenWebUiElicitationValue(name: 'day', text: '2026-02-30'),
        ]),
      ).equals('day');
      // As RFC 3339, which Open WebUI checks the answer against when its
      // server has the checker: otherwise the server cancels the form.
      for (final eta in [
        '2026-12-15',
        '2026-12-15 08:30:00Z',
        '2026-12-15T08:30Z',
        '2026-12-15T24:00:00Z',
        '2026-12-15T08:30:60Z',
        '2026-02-30T08:30:00Z',
        '2026-12-15T08:30:00',
        '2026-12-15T08:30:00+2:00',
      ]) {
        check(
          because: eta,
          invalid([OpenWebUiElicitationValue(name: 'eta', text: eta)]),
        ).equals('eta');
      }
      for (final eta in [
        '2026-12-15T08:30:00Z',
        '2026-12-15t08:30:00.25z',
        '2028-02-29T23:59:59-05:30',
      ]) {
        check(
          because: eta,
          invalid([OpenWebUiElicitationValue(name: 'eta', text: eta)]),
        ).isNull();
      }
      check(
        invalid(const [OpenWebUiElicitationValue(name: 'crew', text: '2.5')]),
      ).equals('crew');
      check(
        invalid(const [OpenWebUiElicitationValue(name: 'crew', text: '13')]),
      ).equals('crew');
      check(
        invalid(const [OpenWebUiElicitationValue(name: 'draft', text: 'deep')]),
      ).equals('draft');
      check(
        invalid(const [
          OpenWebUiElicitationValue(name: 'berth', choices: [2]),
        ]),
      ).equals('berth');
      check(
        invalid(const [
          OpenWebUiElicitationValue(name: 'extras', choices: [0, 1]),
        ]),
      ).equals('extras');
    });
  });
}
