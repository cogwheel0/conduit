import 'dart:io';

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
  test('a plain string, escaped for .strings and for Swift', () {
    final out = _generate(
      {
        'en': _en({'note': 'Say "hi" \\ 100% done\nnext'}),
        'pl': {'note': 'Powiedz "cześć"'},
        'zh': {'note': '你好'},
        'zh_Hant': {'note': '你好'},
      },
      ['note'],
    );
    check(out.keys).unorderedEquals([
      'en.lproj/Localizable.strings',
      'pl.lproj/Localizable.strings',
      'zh-Hans.lproj/Localizable.strings',
      'zh-Hant.lproj/Localizable.strings',
      'Strings.generated.swift',
    ]);
    // No format is applied to a string without placeholders, so % stays.
    check(out['en.lproj/Localizable.strings']!)
      ..contains('/* Invented note. */')
      ..contains(r'"note" = "Say \"hi\" \\ 100% done\nnext";');
    check(out['pl.lproj/Localizable.strings']!)
        .contains(r'"note" = "Powiedz \"cześć\"";');
    check(out['Strings.generated.swift']!)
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
    check(out['en.lproj/Localizable.strings']!)
        .contains(r'"byOwner" = "%1$@ by %2$@, %3$ld left (5%%)";');
    check(out['de.lproj/Localizable.strings']!)
        .contains(r'"byOwner" = "%2$@: %1$@ (%3$ld)";');
    check(out['Strings.generated.swift']!)
      ..contains(
        'public func byOwner(item a1: String, owner a2: String, count a3: Int) '
        '-> String {',
      )
      ..contains(
        'self.table.format("byOwner", [a1 as NSString, a2 as NSString, a3])',
      );
  });

  test('a plural becomes a stringsdict entry with every category', () {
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
    check(out['en.lproj/Localizable.strings']!)
        .not((it) => it.contains('"boxes"'));
    check(out['en.lproj/Localizable.stringsdict']!)
      ..contains('<string>%1\$@: %2\$#@count_1@</string>')
      ..contains('<key>zero</key>\n\t\t\t<string>none</string>')
      ..contains('<key>one</key>\n\t\t\t<string>%2\$ld box</string>')
      ..contains('<key>other</key>\n\t\t\t<string>%2\$ld boxes</string>');
    check(out['pl.lproj/Localizable.stringsdict']!)
      ..contains('<key>few</key>\n\t\t\t<string>%2\$ld pudełka</string>')
      ..contains('<key>many</key>\n\t\t\t<string>%2\$ld pudełek</string>');
    check(
      out['Strings.generated.swift']!,
    ).contains('public func boxes(room a1: String, count a2: Int) -> String {');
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
    final dict = _generate(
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
    )['en.lproj/Localizable.stringsdict']!;
    check(dict).contains('<string>%1\$#@n_1@ %1\$#@n_2@ %2\$#@n1_3@</string>');
    for (final variable in ['n_1', 'n_2', 'n1_3']) {
      check('<key>$variable</key>'.allMatches(dict).length).equals(1);
    }
  });

  test('descriptions cannot end their comments early', () {
    const description = 'A---B */ ends with a hyphen -';
    final out = generateStrings(
      StringsInput(
        arbs: {
          'en': {
            'plain': 'Plain',
            '@plain': {'description': description},
            'count': '{n, plural, other{# items}}',
            '@count': {
              'description': description,
              'placeholders': {
                'n': {'type': 'int'},
              },
            },
          },
        },
        keys: ['plain', 'count'],
        typeName: 'Strings',
        access: '',
      ),
      swiftFile: 'Strings.generated.swift',
    );
    final strings = out['en.lproj/Localizable.strings']!;
    final dict = out['en.lproj/Localizable.stringsdict']!;
    check(strings).contains('/* A---B * / ends with a hyphen - */');
    // XML: no `--` inside a comment, and no `-` right before its `-->`.
    for (final match in RegExp(r'<!--(.*?)-->').allMatches(dict)) {
      check(match[1]!)
        ..not((it) => it.contains('--'))
        ..not((it) => it.endsWith('-'));
    }
    check(dict).contains('<!-- A- - -B */ ends with a hyphen -  -->');

    if (Platform.isMacOS) {
      final dir = Directory.systemTemp.createTempSync('ios_strings_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      for (final (name, text) in [
        ('Localizable.strings', strings),
        ('Localizable.stringsdict', dict),
      ]) {
        final file = File('${dir.path}/$name')..writeAsStringSync(text);
        final lint = Process.runSync('plutil', ['-lint', file.path]);
        check(lint.exitCode).equals(0);
      }
    }
  });

  test('the key list skips comments and blank lines', () {
    check(parseKeyList('# head\n\none\n  two  # why\n#three\n'))
        .deepEquals(['one', 'two']);
  });
}
