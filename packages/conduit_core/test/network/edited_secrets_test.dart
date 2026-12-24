import 'package:conduit_core/network/edited_secrets.dart';
import 'package:test/test.dart';

const _s = 'https://saved.example:443';
const _a = 'https://a.example:443';
const _b = 'https://b.example:443';

void main() {
  EditedSecrets form() => EditedSecrets(
    savedFor: _s,
    headers: const {'X-Gate': 'saved', 'X-Tenant': 'ada'},
  );

  // Each server's row says what is sent there of what was typed at one.
  for (final (typedAt, sentAt) in [
    for (final typedAt in [_s, _a, _b])
      for (final sentAt in [_s, _a, _b]) (typedAt, sentAt),
  ]) {
    test('typed at $typedAt, sent at $sentAt', () {
      final secrets = form()..server = typedAt;
      for (final field in SecretField.values) {
        secrets.type(field, 'typed');
      }
      secrets
        ..type('X-Gate', 'typed')
        ..type('X-New', 'typed')
        ..server = sentAt;

      final here = typedAt == sentAt;
      for (final field in SecretField.values) {
        expect(secrets.text(field), here ? 'typed' : '');
        expect(secrets.isTyped(field), here);
      }
      expect(secrets.toSend, {
        if (here) ...{'X-Gate': 'typed', 'X-New': 'typed'},
        if (!here && sentAt == _s) 'X-Gate': 'saved',
        if (sentAt == _s) 'X-Tenant': 'ada',
      });
      expect(secrets.asking, [
        if (sentAt != _s) ...[
          if (!here) 'X-Gate',
          'X-Tenant',
          // One added elsewhere does not vanish without a word.
          if (!here) 'X-New',
        ],
      ]);
      // Back where it was typed, it is there again.
      secrets.server = typedAt;
      expect(secrets.text(SecretField.key), 'typed');
      expect(secrets.toSend['X-New'], 'typed');
    });
  }

  test('typed at $_a, sent at $_b, with nothing saved yet', () {
    final secrets = EditedSecrets()
      ..server = _a
      ..type(SecretField.key, 'typed')
      ..type('X-New', 'typed')
      // Test fails, and the address is corrected.
      ..claim()
      ..server = _b;
    expect(secrets.text(SecretField.key), 'typed');
    expect(secrets.toSend, {'X-New': 'typed'});
    expect(secrets.asking, isEmpty);
  });

  for (final (removedAt, there) in [
    (_s, {_s: 'gone', _a: 'gone', _b: 'gone'}),
    (_a, {_s: 'saved', _a: 'gone', _b: 'asks'}),
  ]) {
    test('a saved header removed at $removedAt', () {
      final secrets = form()
        ..server = removedAt
        ..type('X-Gate', null);
      expect({
        for (final at in [_s, _a, _b])
          at: switch ((secrets..server = at).headers['X-Gate']) {
            null => 'gone',
            (value: _, asked: true) => 'asks',
            (:final value, asked: false) => value,
          },
      }, there);
    });
  }

  test('a header asks until it has a value that is not blank', () {
    final secrets = form()
      ..server = _a
      ..type('X-Gate', ' ')
      ..type('X-New', '');
    expect(secrets.asking, ['X-Gate', 'X-Tenant']);
    expect(secrets.toSend, {'X-New': ''}, reason: 'one added may be empty');
    secrets.type('X-Gate', 'typed');
    expect(secrets.asking, ['X-Tenant']);
    expect(secrets.headers.keys, ['X-Gate', 'X-Tenant', 'X-New']);
  });

  test('two spellings of a name are two headers', () {
    final secrets = EditedSecrets(
      savedFor: _s,
      headers: const {'x-gate': '1', 'X-Gate': '2'},
    )..type('X-Gate', 'typed');
    expect(secrets.toSend, {'x-gate': '1', 'X-Gate': 'typed'});
    expect((secrets..type('X-Gate', null)).toSend, {'x-gate': '1'});
  });

  test('what is typed before the address can be read is for the server it is '
      'first used at', () {
    final secrets = form()
      ..server = null
      ..type(SecretField.key, 'early');
    // Letter by letter, every address on the way can be read.
    for (final at in ['https://a:443', _a]) {
      expect((secrets..server = at).text(SecretField.key), 'early');
    }
    secrets
      ..claim()
      ..server = _b;
    expect(secrets.text(SecretField.key), '');
    expect((secrets..server = _a).text(SecretField.key), 'early');
  });
}
