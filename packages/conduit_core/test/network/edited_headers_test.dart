import 'package:conduit_core/network/edited_headers.dart';
import 'package:test/test.dart';

void main() {
  final saved = EditedHeaders.saved(const {'X-Gate': 'old', 'X-Tenant': 'ada'});

  test('at the saved server the saved values go along', () {
    expect(saved.asking(another: false), isEmpty);
    expect(saved.toSend(another: false), {'X-Gate': 'old', 'X-Tenant': 'ada'});
  });

  test('at another server each asks for its own value, and none goes along '
      'without one', () {
    expect(saved.asking(another: true), ['X-Gate', 'X-Tenant']);
    expect(saved.toSend(another: true), isEmpty);

    final one = saved.withValue('x-gate', 'new', another: true);
    expect(one.asking(another: true), ['X-Tenant']);
    expect(one.toSend(another: true), {'X-Gate': 'new'});
    expect(one.withValue('X-Gate', ' ', another: true).asking(another: true), [
      'X-Gate',
      'X-Tenant',
    ]);
    expect(one.without('X-Tenant').asking(another: true), isEmpty);
  });

  test('back at the saved server the saved values are there again, and those '
      'typed for the other one stay behind', () {
    final typed = saved
        .withValue('X-Gate', 'new', another: true)
        .withValue('X-Tenant', 'grace', another: true);
    expect(typed.toSend(another: false), {'X-Gate': 'old', 'X-Tenant': 'ada'});
  });

  test(
    'a header added in the form goes to the server saved, and never asks',
    () {
      final added = saved.withValue('X-New', '', another: true);
      expect(added.asking(another: true), ['X-Gate', 'X-Tenant']);
      expect(added.toSend(another: true), {'X-New': ''});
      expect(added.toSend(another: false).keys, [
        'X-Gate',
        'X-Tenant',
        'X-New',
      ]);
    },
  );

  test('a value typed at the saved server takes the saved one\'s place', () {
    final replaced = saved.withValue('X-Gate', 'newer', another: false);
    expect(replaced.toSend(another: false)['X-Gate'], 'newer');
    expect(replaced.asking(another: true), ['X-Tenant']);
  });

  test('a secret typed for one server is not in the field for the other', () {
    final key = SecretsByServer<String>();
    expect(key.follow(another: false, now: 'typed first'), 'typed first');
    expect(key.follow(another: true, now: 'typed first'), 'typed first');
    expect(key.follow(another: false, now: 'for new'), 'typed first');
    expect(key.follow(another: true, now: 'for old'), 'for new');
    expect(key.follow(another: false, now: 'for new'), 'for old');
  });
}
