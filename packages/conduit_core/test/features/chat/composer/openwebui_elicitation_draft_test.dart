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
    check(
      draft.check().answer?['content'] as Map<String, dynamic>?,
    ).isNotNull().deepEquals({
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
}
