// Writes the strings native iPhone screens use, from the app's ARB files, into
// the ios/ConduitStrings Swift package as code: `ConduitStrings.generated.swift`
// holds each locale's strings and plural rule, and a typed accessor per key.
// The package has no resources, so linking it copies nothing into the app.
//
//   dart run tool/generate_ios_strings.dart           # write them
//   dart run tool/generate_ios_strings.dart --check   # exit 1 when stale
//
// Only the keys listed in ios/ConduitStrings/keys.txt are written. It also
// regenerates the package's test fixtures (ios/ConduitStrings/Tests/Fixtures),
// which carry the plurals and placeholders the Swift tests check.
//
// The ICU subset it turns into Apple's formats (what a `.stringsdict` would
// carry, as Swift values) is the one tool/src/arb_messages.dart reads.
// Anything else in a listed key stops the run with the key's name, rather
// than ship a string that reads differently on iOS.
import 'dart:io';

import 'src/arb_messages.dart';

export 'src/arb_messages.dart' show StringsException, parseKeyList;

const ArbTarget _ios = ArbTarget(
  tool: 'tool/generate_ios_strings.dart',
  name: 'iOS',
);

/// What a run reads: ARB files by locale (`en`, `zh_Hant`), the listed keys,
/// and where the output goes.
class StringsInput {
  StringsInput({
    required this.arbs,
    required this.keys,
    required this.typeName,
    required this.access,
    this.imports = const [],
  });

  /// ARB locale (as the file name has it) → the file's decoded JSON.
  final Map<String, Map<String, Object?>> arbs;
  final List<String> keys;

  /// The Swift type the accessors extend.
  final String typeName;

  /// `public` for the package's own accessors, `` for the test fixtures.
  final String access;

  /// Modules the Swift file imports besides Foundation.
  final List<String> imports;
}

/// Generated file contents by path, relative to the output's root: the Swift
/// file named [swiftFile].
Map<String, String> generateStrings(
  StringsInput input, {
  required String swiftFile,
}) {
  checkListedKeys(
    input.arbs,
    input.keys,
    keysFile: 'ios/ConduitStrings/keys.txt',
    target: _ios,
  );
  final en = input.arbs['en']!;
  final locales = orderedLocales(input.arbs.keys);

  final entries = [
    for (final key in input.keys) MessageEntry.read(key, en, _ios),
  ];
  _checkNames(entries, input.typeName);

  final tables = <String, String>{};
  for (final locale in locales) {
    final arb = input.arbs[locale]!;
    final rule = _pluralRules[locale.split('_').first];
    if (rule == null) {
      throw StringsException(
        'No plural rule for "$locale": add its CLDR rule for whole numbers '
        'to PluralRule in ios/ConduitStrings/Sources/ConduitStrings/'
        'StringTable.swift and to _pluralRules in '
        'tool/generate_ios_strings.dart.',
      );
    }
    final table = StringBuffer('(.$rule, [\n');
    for (final entry in entries) {
      final nodes = parseMessage(
        arb[entry.key]! as String,
        entry.key,
        locale,
        _ios,
      );
      entry.validate(nodes, locale);
      table.writeln(
        '        ${_swiftString(entry.key)}: '
        '${_swiftEntry(nodes, entry, locale)},',
      );
    }
    table.write('      ])');
    tables[locale] = table.toString();
  }
  return {swiftFile: _swift(entries, locales, tables, input)};
}

/// Each ARB language's `PluralRule` case: CLDR's rule for whole numbers.
const Map<String, String> _pluralRules = {
  'en': 'oneOther',
  'de': 'oneOther',
  'nl': 'oneOther',
  'es': 'oneManyOther',
  'it': 'oneManyOther',
  'fr': 'french',
  'cs': 'czech',
  'sk': 'czech',
  'pl': 'polish',
  'ru': 'russian',
  'ja': 'otherOnly',
  'ko': 'otherOnly',
  'zh': 'otherOnly',
};

/// One locale's message as a `StringTableEntry`: text as written, a format,
/// or a format with plural variables, as a `.stringsdict` entry has them.
String _swiftEntry(List<MessageNode> nodes, MessageEntry entry, String locale) {
  if (!hasPlural(nodes)) {
    return entry.args.isEmpty
        ? '.text(${_swiftString(_plainText(nodes))})'
        : '.format(${_swiftString(_format(nodes, entry, locale, inPlural: null))})';
  }
  final variables = [
    for (final plural in nodes.whereType<MessagePlural>())
      '.init(name: ${_swiftString(_variable(plural, nodes))}, '
          'argument: ${entry.position(plural.name)}, cases: [${[for (final category in pluralCategories)
            if (plural.cases[category] case final body?) '.$category: '
                  '${_swiftString(_format(body, entry, locale, inPlural: plural))}'].join(', ')}])',
  ];
  return '.plural(${_swiftString(_format(nodes, entry, locale, inPlural: null))}, '
      '[${variables.join(', ')}])';
}

/// Apple's name for an ARB locale: Flutter's `zh` is Simplified Chinese.
String appleLocalization(String arbLocale) => switch (arbLocale) {
  'zh' => 'zh-Hans',
  'zh_Hant' => 'zh-Hant',
  _ => arbLocale.replaceAll('_', '-'),
};

// Apple formats ----------------------------------------------------------------

/// Argument N is `%N$…` in every locale.
String _specifier(MessageEntry entry, String name) {
  final arg = entry.args[entry.position(name) - 1];
  return '%${entry.position(name)}\$${arg.type == ArgType.int ? 'ld' : '@'}';
}

String _plainText(List<MessageNode> nodes) =>
    nodes.map((node) => (node as MessageText).text).join();

/// A format string: `%` doubled, placeholders positional. Inside a plural's
/// case, `#` is that plural's number.
String _format(
  List<MessageNode> nodes,
  MessageEntry entry,
  String locale, {
  required MessagePlural? inPlural,
}) {
  final out = StringBuffer();
  for (final node in nodes) {
    switch (node) {
      case MessageText(:final text):
        out.write(text.replaceAll('%', '%%'));
      case MessageRef(:final name):
        out.write(_specifier(entry, name));
      case MessageHash():
        out.write(_specifier(entry, inPlural!.name));
      case MessagePlural(:final name):
        out.write('%${entry.position(name)}\$#@${_variable(node, nodes)}@');
    }
  }
  return out.toString();
}

/// The variable for a plural: its argument's name and its place
/// among the message's plurals, so no two plurals of a message share one
/// (`n` twice and `n1` once give `n_1`, `n_2` and `n1_3`).
String _variable(MessagePlural plural, List<MessageNode> siblings) =>
    '${plural.name}_${siblings.whereType<MessagePlural>().toList().indexOf(plural) + 1}';

// Swift ------------------------------------------------------------------------

const Set<String> _swiftKeywords = {
  'associatedtype',
  'class',
  'deinit',
  'enum',
  'extension',
  'fileprivate',
  'func',
  'import',
  'init',
  'inout',
  'internal',
  'let',
  'open',
  'operator',
  'private',
  'precedencegroup',
  'protocol',
  'public',
  'rethrows',
  'static',
  'struct',
  'subscript',
  'typealias',
  'var',
  'break',
  'case',
  'catch',
  'continue',
  'default',
  'defer',
  'do',
  'else',
  'fallthrough',
  'for',
  'guard',
  'if',
  'in',
  'repeat',
  'return',
  'throw',
  'switch',
  'where',
  'while',
  'Any',
  'as',
  'await',
  'false',
  'is',
  'nil',
  'self',
  'Self',
  'super',
  'throws',
  'true',
  'try',
  'Type',
};

/// Members the hand-written `StringTable` users already have.
const Set<String> _reserved = {
  'localization',
  'localizations',
  'textAccessors',
  'table',
  'text',
  'format',
  'system',
};

void _checkNames(List<MessageEntry> entries, String typeName) {
  for (final entry in entries) {
    if (!RegExp(r'^[a-z][A-Za-z0-9_]*$').hasMatch(entry.key)) {
      throw StringsException(
        '${entry.key}: not a lowerCamelCase name, so it cannot be a Swift '
        'accessor.',
      );
    }
    if (_swiftKeywords.contains(entry.key)) {
      throw StringsException(
        '${entry.key}: a Swift keyword, so it cannot be an accessor.',
      );
    }
    for (final arg in entry.args) {
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9_]*$').hasMatch(arg.name)) {
        throw StringsException(
          '${entry.key}: placeholder "${arg.name}" cannot be a Swift argument '
          'label.',
        );
      }
    }
    if (_reserved.contains(entry.key)) {
      throw StringsException(
        '${entry.key}: the name of a member $typeName already has.',
      );
    }
  }
}

String _swiftName(String name) =>
    _swiftKeywords.contains(name) ? '`$name`' : name;

/// An argument label may be any keyword but these three without backticks.
String _swiftLabel(String name) =>
    const {'inout', 'var', 'let'}.contains(name) ? '`$name`' : name;

String _swiftString(String text) {
  final out = StringBuffer('"');
  for (final rune in text.runes) {
    out.write(switch (rune) {
      0x5C => r'\\',
      0x22 => r'\"',
      0x0A => r'\n',
      0x0D => r'\r',
      0x09 => r'\t',
      < 0x20 => '\\u{${rune.toRadixString(16)}}',
      _ => String.fromCharCode(rune),
    });
  }
  out.write('"');
  return out.toString();
}

String _swift(
  List<MessageEntry> entries,
  List<String> locales,
  Map<String, String> tables,
  StringsInput input,
) {
  final access = input.access.isEmpty ? '' : '${input.access} ';
  final out = StringBuffer()
    ..writeln(
      '// Generated by tool/generate_ios_strings.dart from lib/l10n/app_*.arb '
      'and keys.txt.',
    )
    ..writeln('// Do not edit.')
    ..writeln()
    ..writeln('import Foundation');
  for (final module in input.imports) {
    out.writeln('import $module');
  }
  out
    ..writeln()
    ..writeln('extension ${input.typeName} {')
    ..writeln(
      '  /// The localizations the package carries, one per ARB locale, '
      'English first.',
    )
    ..writeln(
      '  ${access}static let localizations: [String] = '
      '[${locales.map((l) => _swiftString(appleLocalization(l))).join(', ')}]',
    )
    ..writeln()
    ..writeln(
      "  /// A localization's plural rule and strings by key; English for one",
    )
    ..writeln('  /// not listed.')
    ..writeln(
      '  static func table(_ localization: String) -> '
      '(rule: PluralRule, entries: [String: StringTableEntry]) {',
    )
    ..writeln('    switch localization {');
  for (final locale in locales.where((locale) => locale != 'en')) {
    out
      ..writeln('    case ${_swiftString(appleLocalization(locale))}:')
      ..writeln('      return ${tables[locale]}');
  }
  out
    ..writeln('    default:')
    ..writeln('      return ${tables['en']}')
    ..writeln('    }')
    ..writeln('  }')
    ..writeln()
    ..writeln('  /// The accessors without placeholders by key, for the tests.')
    ..writeln(
      '  static let textAccessors: [(key: String, accessor: '
      'KeyPath<${input.typeName}, String>)] = [',
    );
  for (final entry in entries.where((entry) => entry.args.isEmpty)) {
    out.writeln(
      '    (${_swiftString(entry.key)}, \\.${_swiftName(entry.key)}),',
    );
  }
  out.writeln('  ]');
  for (final entry in entries) {
    final name = _swiftName(entry.key);
    out
      ..writeln()
      ..writeln('  /// ${entry.english.replaceAll('\n', r'\n')}')
      ..writeln('  ///')
      ..writeln('  /// ${entry.description.replaceAll('\n', ' ')}');
    if (entry.args.isEmpty) {
      out.writeln(
        '  ${access}var $name: String { '
        'self.table.text(${_swiftString(entry.key)}) }',
      );
      continue;
    }
    // The placeholder names are the labels; the body names the values
    // a1, a2, … so no placeholder (`table`, `self`, a keyword) can hide what
    // the body uses.
    final params = [
      for (final (i, arg) in entry.args.indexed)
        '${_swiftLabel(arg.name)} a${i + 1}: '
            '${arg.type == ArgType.int ? 'Int' : 'String'}',
    ].join(', ');
    final values = [
      for (final (i, arg) in entry.args.indexed)
        arg.type == ArgType.int ? 'a${i + 1}' : 'a${i + 1} as NSString',
    ].join(', ');
    out
      ..writeln('  ${access}func $name($params) -> String {')
      ..writeln('    self.table.format(${_swiftString(entry.key)}, [$values])')
      ..writeln('  }');
  }
  out.writeln('}');
  return out.toString();
}

// Files ------------------------------------------------------------------------

/// One generated set: its inputs and the folder its Swift file goes in.
class _Target {
  _Target({
    required this.arbDir,
    required this.keysFile,
    required this.swiftDir,
    required this.typeName,
    required this.access,
    this.imports = const [],
  });

  final String arbDir;
  final String keysFile;
  final String swiftDir;
  final String typeName;
  final String access;
  final List<String> imports;

  String get swiftFile => '$typeName.generated.swift';

  Map<String, String> generate(String root) {
    final generated = generateStrings(
      StringsInput(
        arbs: readArbDirectory('$root/$arbDir'),
        keys: parseKeyList(File('$root/$keysFile').readAsStringSync()),
        typeName: typeName,
        access: access,
        imports: imports,
      ),
      swiftFile: swiftFile,
    );
    return {
      for (final MapEntry(:key, :value) in generated.entries)
        '$swiftDir/$key': value,
    };
  }

  /// What the folder holds now that a run would write or remove.
  Iterable<String> existing(String root) sync* {
    for (final entity in Directory('$root/$swiftDir').listSync()) {
      if (entity is File && entity.path.endsWith('.generated.swift')) {
        yield entity.path.substring(root.length + 1);
      }
    }
  }
}

final List<_Target> _targets = [
  _Target(
    arbDir: 'lib/l10n',
    keysFile: 'ios/ConduitStrings/keys.txt',
    swiftDir: 'ios/ConduitStrings/Sources/ConduitStrings',
    typeName: 'ConduitStrings',
    access: 'public',
  ),
  _Target(
    arbDir: 'ios/ConduitStrings/Tests/Fixtures',
    keysFile: 'ios/ConduitStrings/Tests/Fixtures/keys.txt',
    swiftDir: 'ios/ConduitStrings/Tests/ConduitStringsTests',
    typeName: 'FixtureStrings',
    access: '',
    imports: ['ConduitStrings'],
  ),
];

void main(List<String> args) {
  final check = args.contains('--check');
  final root = Directory.fromUri(Platform.script.resolve('..')).path
      .replaceFirst(RegExp(r'/$'), '');
  final stale = <String>[];
  var written = 0;
  try {
    for (final target in _targets) {
      final files = target.generate(root);
      for (final MapEntry(key: path, value: text) in files.entries) {
        final file = File('$root/$path');
        if (file.existsSync() && file.readAsStringSync() == text) continue;
        stale.add(path);
        if (!check) {
          file
            ..createSync(recursive: true)
            ..writeAsStringSync(text);
          written++;
        }
      }
      for (final path in target.existing(root)) {
        if (files.containsKey(path)) continue;
        stale.add(path);
        if (!check) File('$root/$path').deleteSync();
      }
    }
  } on StringsException catch (error) {
    stderr.writeln('error: $error');
    exitCode = 1;
    return;
  }
  if (check) {
    if (stale.isNotEmpty) {
      stderr.writeln(
        'The iOS strings are stale (${stale.join(', ')}): run '
        '`dart run tool/generate_ios_strings.dart` and commit what it writes.',
      );
      exitCode = 1;
    }
    return;
  }
  stdout.writeln(
    stale.isEmpty
        ? 'The iOS strings are up to date.'
        : 'Updated ${stale.length} files ($written written).',
  );
}
