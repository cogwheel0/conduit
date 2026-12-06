import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/generate_ios_strings.dart';

Map<String, String> _generate(
  Map<String, Map<String, Object?>> arbs,
  List<String> keys,
) => generateStrings(
  StringsInput(arbs: arbs, keys: keys, typeName: 'Strings', access: 'public'),
  swiftFile: 'Strings.generated.swift',
);

Map<String, Object?> _en(Map<String, Object?> messages) => {
  '@@locale': 'en',
  for (final MapEntry(:key, :value) in messages.entries) ...{
    key: value is (String, Map<String, Object?>) ? value.$1 : value,
    '@$key': {
      'description': 'Invented $key.',
      if (value is (String, Map<String, Object?>)) 'placeholders': value.$2,
    },
  },
};

void main() {
  test('a plain string, escaped for Swift, in each locale\'s table', () {
    final out = _generate(
      {
        'en': _en({'note': 'Say "hi" \\ 100% done\nnext'}),
        'pl': {'note': 'Powiedz "cześć"'},
        'zh': {'note': '你好'},
        'zh_Hant': {'note': '你好'},
      },
      ['note'],
    );
    // The package has no resources: the Swift file is all there is.
    check(out.keys).deepEquals(['Strings.generated.swift']);
    // No format is applied to a string without placeholders, so % stays.
    check(out['Strings.generated.swift']!)
      ..contains(
        '    default:\n'
        '      return (.oneOther, [\n'
        '        "note": .text("Say \\"hi\\" \\\\ 100% done\\nnext"),',
      )
      ..contains(
        '    case "pl":\n'
        '      return (.polish, [\n'
        '        "note": .text("Powiedz \\"cześć\\""),',
      )
      ..contains('    case "zh-Hans":\n      return (.otherOnly, [')
      ..contains('    case "zh-Hant":\n      return (.otherOnly, [')
      ..contains(
        'public static let localizations: [String] = '
        '["en", "pl", "zh-Hans", "zh-Hant"]',
      )
      ..contains('public var note: String { self.table.text("note") }')
      ..contains(r'("note", \.note),');
  });

  test('placeholders are positional, typed, and reordered per locale', () {
    final out = _generate(
      {
        'en': _en({
          'byOwner': (
            '{item} by {owner}, {count} left (5%)',
            {
              'item': {'type': 'String'},
              'owner': <String, Object?>{},
              'count': {'type': 'int'},
            },
          ),
        }),
        'de': {'byOwner': '{owner}: {item} ({count})'},
      },
      ['byOwner'],
    );
    check(out['Strings.generated.swift']!)
      ..contains(r'"byOwner": .format("%1$@ by %2$@, %3$ld left (5%%)"),')
      ..contains(r'"byOwner": .format("%2$@: %1$@ (%3$ld)"),')
      ..contains(
        'public func byOwner(item a1: String, owner a2: String, count a3: Int) '
        '-> String {',
      )
      ..contains(
        'self.table.format("byOwner", [a1 as NSString, a2 as NSString, a3])',
      );
  });

  test('a plural keeps its format and every category it has', () {
    final out = _generate(
      {
        'en': _en({
          'boxes': (
            '{room}: {count, plural, =0{none} one{# box} other{{count} boxes}}',
            {
              'room': {'type': 'String'},
              'count': {'type': 'int'},
            },
          ),
        }),
        'pl': {
          'boxes':
              '{room}: {count, plural, one{# pudełko} few{# pudełka} '
              'many{# pudełek} other{# pudełka}}',
        },
      },
      ['boxes'],
    );
    check(out['Strings.generated.swift']!)
      ..contains(
        r'"boxes": .plural("%1$@: %2$#@count_1@", [.init(name: "count_1", '
        r'argument: 2, cases: [.zero: "none", .one: "%2$ld box", '
        r'.other: "%2$ld boxes"])]),',
      )
      ..contains(
        r'cases: [.one: "%2$ld pudełko", .few: "%2$ld pudełka", '
        r'.many: "%2$ld pudełek", .other: "%2$ld pudełka"]',
      )
      ..contains(
        'public func boxes(room a1: String, count a2: Int) -> String {',
      );
  });

  test('a listed key missing from the template or a locale fails', () {
    final arbs = {
      'en': _en({'kept': 'Kept'}),
      'fr': {'kept': 'Gardé'},
      'ja': <String, Object?>{},
    };
    check(() => _generate(arbs, ['kept']))
        .throws<StringsException>()
        .has((e) => e.message, 'message')
        .contains('kept (ja)');
    check(() => _generate(arbs, ['renamed']))
        .throws<StringsException>()
        .has((e) => e.message, 'message')
        .contains('renamed (en), renamed (fr), renamed (ja)');
    check(
      () => _generate(
        {
          'fr': {'kept': 'Gardé'},
        },
        ['kept'],
      ),
    ).throws<StringsException>();
  });

  test('ICU the iOS output cannot carry fails with the key', () {
    void fails(String message, String why, {Map<String, Object?>? ph}) {
      check(
          () => _generate(
            {
              'en': _en({'odd': ph == null ? message : (message, ph)}),
            },
            ['odd'],
          ),
        ).throws<StringsException>().has((e) => e.message, 'message')
        ..contains('odd')
        ..contains(why);
    }

    fails('{who, select, a{A} other{B}}', '"select" arguments');
    fails('{n, plural, =1{one} other{more}}', 'plural case "=1"');
    fails('{n, plural, one{one}}', 'without "other"');
    fails(
      '{n, plural, other{{m, plural, other{x}}}}',
      'plural inside a plural',
    );
    fails(
      'Total {n}',
      'typed double',
      ph: {
        'n': {'type': 'double'},
      },
    );
    fails(
      'On {d}',
      'typed DateTime',
      ph: {
        'd': {'type': 'DateTime'},
      },
    );
    fails(
      '{n}',
      'has a format',
      ph: {
        'n': {'type': 'int', 'format': 'compact'},
      },
    );
    fails('Open {x', 'expected');
  });

  test('a translation may not use a placeholder the template lacks', () {
    check(
        () => _generate(
          {
            'en': _en({'hello': 'Hello'}),
            'it': {'hello': 'Ciao {name}'},
          },
          ['hello'],
        ),
      ).throws<StringsException>().has((e) => e.message, 'message')
      ..contains('hello (it)')
      ..contains('{name}');
  });

  test('placeholders named like the table or a keyword still compile', () {
    final swift = _generate(
      {
        'en': _en({
          'placed': (
            '{table} by {self} in {var}',
            {
              'table': {'type': 'String'},
              'self': {'type': 'String'},
              'var': {'type': 'int'},
            },
          ),
        }),
      },
      ['placed'],
    )['Strings.generated.swift']!;
    check(swift)
      ..contains(
        'public func placed(table a1: String, self a2: String, `var` a3: Int) '
        '-> String {',
      )
      ..contains(
        'self.table.format("placed", [a1 as NSString, a2 as NSString, a3])',
      );

    for (final (key, message) in [('default', 'Hi'), ('odd', '{_x}')]) {
      check(
            () => _generate(
              {
                'en': _en({key: message}),
              },
              [key],
            ),
          )
          .throws<StringsException>()
          .has((e) => e.message, 'message')
          .contains(key);
    }
  });

  test('every plural of a message gets its own variable', () {
    final swift = _generate(
      {
        'en': _en({
          'pets': (
            '{n, plural, other{# cats}} {n, plural, other{# hats}} '
                '{n1, plural, other{# dogs}}',
            {
              'n': {'type': 'int'},
              'n1': {'type': 'int'},
            },
          ),
        }),
      },
      ['pets'],
    )['Strings.generated.swift']!;
    check(swift).contains(r'.plural("%1$#@n_1@ %1$#@n_2@ %2$#@n1_3@", [');
    for (final (variable, argument) in [('n_1', 1), ('n_2', 1), ('n1_3', 2)]) {
      check('name: "$variable", argument: $argument,'.allMatches(swift).length)
          .equals(1);
    }
  });

  test('a locale without a plural rule fails, naming it', () {
    check(
          () => _generate(
            {
              'en': _en({'hello': 'Hello'}),
              'pt': {'hello': 'Olá'},
            },
            ['hello'],
          ),
        )
        .throws<StringsException>()
        .has((e) => e.message, 'message')
        .contains('No plural rule for "pt"');
  });

  test(
    'a description or a message on several lines stays one comment line',
    () {
      final swift = _generate(
        {
          'en': {
            'plain': 'Line one\nline two',
            '@plain': {'description': 'Spans\ntwo lines.'},
          },
        },
        ['plain'],
      )['Strings.generated.swift']!;
      check(swift)
        ..contains('  /// Line one\\nline two\n')
        ..contains('  /// Spans two lines.\n');
    },
  );

  test('the key list skips comments and blank lines', () {
    check(parseKeyList('# head\n\none\n  two  # why\n#three\n'))
        .deepEquals(['one', 'two']);
  });
}
