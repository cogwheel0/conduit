import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_choices.dart';
import 'package:test/test.dart';

const _hermes = '${kHermesModelIdPrefix}agent:default';

String _asking(String options) =>
    '::choice{title="Which tide?" options="$options"}';

List<String>? _offered(
  String text, {
  String? model = _hermes,
  bool isLast = true,
  bool finished = true,
  bool readOnly = false,
  bool waiting = false,
}) => hermesQuestionToAnswer(
  text,
  chatId: 'chat',
  model: model,
  isLast: isLast,
  finished: finished,
  readOnly: readOnly,
  waiting: () => waiting,
)?.options;

void main() {
  test('only the open question of a Hermes chat is offered', () {
    final text = _asking('High|Low');
    check(_offered(text)).isNotNull().deepEquals(['High', 'Low']);
    check(_offered(text, model: 'demo-large')).isNull();
    check(_offered(text, isLast: false)).isNull();
    check(_offered(text, finished: false)).isNull();
    check(_offered(text, readOnly: true)).isNull();
    check(_offered(text, waiting: true)).isNull();
    check(_offered('::confirm{title="Go out?"}')).isNotNull().isEmpty();
  });

  test('a tap sends what is read, and never a command', () {
    for (final (options, offered) in [
      ('High=/stop|Low=2', ['High', 'Low']),
      ('High|High=2|Low', ['High', 'Low']),
      ('mail@tides.example|Yes/No|🏴‍☠️', [
        'mail@tides.example',
        'Yes/No',
        '🏴‍☠️',
      ]),
      ('/stop|Low', null),
      ('!ls|Low', null),
      ('Read @file:tides.txt|Low', null),
      ('@diff|Low', null),
      ('High\u202E|Low', null),
      ('High\u{E0041}|Low', null),
      ('High\u200B|Low', null),
      ('x' * 80, ['x' * 80]),
      ('x' * 81, null),
      ([for (var i = 0; i < 10; i++) '$i'].join('|'), [
        for (var i = 0; i < 10; i++) '$i',
      ]),
      ([for (var i = 0; i < 11; i++) '$i'].join('|'), null),
    ]) {
      final got = _offered(_asking(options));
      offered == null
          ? check(because: options, got).isNull()
          : check(because: options, got).isNotNull().deepEquals(offered);
    }
  });

  test('several answers go in one message, in the order they were asked in', () {
    const text = '::multiselect{title="Which tides?" options="High|Low, late|Neap"}';
    final question = hermesQuestionToAnswer(
      text,
      chatId: 'chat',
      model: _hermes,
      isLast: true,
      finished: true,
      readOnly: false,
      waiting: () => false,
    )!;
    check(question.several).isTrue();
    check(hermesAnswersChosen(question.options, {'Neap', 'Low, late'}))
        .equals('Low, late\nNeap');
    check(_offered(text, isLast: false)).isNull();
    check(_offered('::multiselect{title="Which?" options="/stop|Low"}')).isNull();
  });
}
