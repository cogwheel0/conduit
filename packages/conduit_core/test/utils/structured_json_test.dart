import 'package:conduit_core/utils/structured_json.dart';
import 'package:test/test.dart';

void main() {
  test('root depth zero, 64 edges and 100000 values inclusive', () {
    Object value = 1;
    for (var i = 0; i < 64; i++) {
      value = [value];
    }
    expect(encodeStructuredJson(value), isNotNull);
    expect(encodeStructuredJson([value]), isNull);
    final wide = List.filled(99999, true, growable: true);
    expect(isBoundedJson(wide), isTrue);
    wide.add(false);
    expect(isBoundedJson(wide), isFalse);
  });

  test('rejects cycles, non-string keys and non-JSON values', () {
    final cycle = <Object>[];
    cycle.add(cycle);
    for (final value in [
      cycle,
      {1: true},
      Object(),
      double.nan,
      double.infinity,
    ]) {
      expect(encodeStructuredJson(value), isNull);
    }
    expect(
      encodeStructuredJson({
        'a': [null, 2.5],
      }),
      '{"a":[null,2.5]}',
    );
  });
}
