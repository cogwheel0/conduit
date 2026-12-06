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
// carry, as Swift values): plain text, `{name}` placeholders typed String or
// int (untyped ones are strings), and `plural` with CLDR categories, `=0` and
// `#`. Anything else in a listed key (`select`,
// `=1`, a double or a date placeholder, a nested plural) stops the run with
// the key's name, rather than ship a string that reads differently on iOS.
import 'dart:convert';
import 'dart:io';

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

/// A listed key the generator cannot write, or a missing one.
class StringsException implements Exception {
  StringsException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Generated file contents by path, relative to the output's root: the Swift
/// file named [swiftFile].
Map<String, String> generateStrings(
  StringsInput input, {
  required String swiftFile,
}) {
  final en = input.arbs['en'];
  if (en == null) throw StringsException('No app_en.arb: it is the template.');
  if (input.keys.isEmpty) throw StringsException('No keys are listed.');
  final duplicate = _firstDuplicate(input.keys);
  if (duplicate != null) {
    throw StringsException('"$duplicate" is listed twice.');
  }

  final locales = input.arbs.keys.toList()
    ..sort((a, b) => a == 'en' ? -1 : (b == 'en' ? 1 : a.compareTo(b)));
  final missing = <String>[];
  for (final key in input.keys) {
    for (final locale in locales) {
      if (input.arbs[locale]![key] is! String) missing.add('$key ($locale)');
    }
  }
  if (missing.isNotEmpty) {
    throw StringsException(
      'Listed keys missing from the ARB files: ${missing.join(', ')}. '
      'Rename or remove them in ios/ConduitStrings/keys.txt as well, then '
      'run `dart run tool/generate_ios_strings.dart`.',
    );
  }

  final entries = [
    for (final key in input.keys) _Entry.read(key, en, input.typeName),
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
      final nodes = _parse(arb[entry.key]! as String, entry.key, locale);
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
String _swiftEntry(List<_Node> nodes, _Entry entry, String locale) {
  if (!_hasPlural(nodes)) {
    return entry.args.isEmpty
        ? '.text(${_swiftString(_plainText(nodes))})'
        : '.format(${_swiftString(_format(nodes, entry, locale, inPlural: null))})';
  }
  final variables = [
    for (final plural in nodes.whereType<_Plural>())
      '.init(name: ${_swiftString(_variable(plural, nodes))}, '
          'argument: ${entry.position(plural.name)}, cases: [${[for (final category in _categories)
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

/// The keys in a keys file: one per line, `#` starts a comment.
List<String> parseKeyList(String text) => [
  for (final line in const LineSplitter().convert(text))
    if (line.split('#').first.trim() case final key when key.isNotEmpty) key,
];

String? _firstDuplicate(List<String> keys) {
  final seen = <String>{};
  for (final key in keys) {
    if (!seen.add(key)) return key;
  }
  return null;
}

// ICU subset ------------------------------------------------------------------

sealed class _Node {}

class _Text extends _Node {
  _Text(this.text);
  final String text;
}

class _Ref extends _Node {
  _Ref(this.name);
  final String name;
}

/// `#` inside a plural: the plural's number.
class _Hash extends _Node {}

class _Plural extends _Node {
  _Plural(this.name, this.cases);
  final String name;

  /// Apple's category (`zero`, `one`, …, `other`) → its message.
  final Map<String, List<_Node>> cases;
}

const List<String> _categories = ['zero', 'one', 'two', 'few', 'many', 'other'];

List<_Node> _parse(String message, String key, String locale) {
  final parser = _Parser(message, key, locale);
  final nodes = parser.message(inPlural: false);
  if (parser.index != message.length) parser.fail('unmatched "}"');
  return nodes;
}

class _Parser {
  _Parser(this.source, this.key, this.locale);
  final String source;
  final String key;
  final String locale;
  int index = 0;

  Never fail(String why) => throw StringsException(
    '$key ($locale): $why, at ${index + 1} in "$source". '
    'tool/generate_ios_strings.dart cannot write it for iOS.',
  );

  List<_Node> message({required bool inPlural}) {
    final nodes = <_Node>[];
    final text = StringBuffer();
    void flush() {
      if (text.isEmpty) return;
      nodes.add(_Text(text.toString()));
      text.clear();
    }

    while (index < source.length) {
      final char = source[index];
      if (char == '}') break;
      if (char == '{') {
        flush();
        nodes.add(_argument());
      } else if (char == '#' && inPlural) {
        flush();
        nodes.add(_Hash());
        index++;
      } else {
        text.write(char);
        index++;
      }
    }
    flush();
    return nodes;
  }

  _Node _argument() {
    index++; // {
    final name = _word();
    if (name.isEmpty) fail('an argument without a name');
    _space();
    if (_peek('}')) {
      index++;
      return _Ref(name);
    }
    _expect(',');
    _space();
    final kind = _word();
    if (kind != 'plural') {
      fail('"$kind" arguments are not supported (only plain and plural)');
    }
    _space();
    _expect(',');
    final cases = <String, List<_Node>>{};
    while (true) {
      _space();
      if (_peek('}')) break;
      final selector = _selector();
      final category = switch (selector) {
        '=0' => 'zero',
        _ when _categories.contains(selector) => selector,
        _ => fail(
          'plural case "$selector" has no iOS equivalent (use a CLDR '
          'category, or =0)',
        ),
      };
      if (cases.containsKey(category)) {
        fail(
          'plural cases "$selector" and "$category" both map to "$category"',
        );
      }
      _space();
      _expect('{');
      final body = message(inPlural: true);
      if (body.any((node) => node is _Plural)) fail('a plural inside a plural');
      cases[category] = body;
      _expect('}');
    }
    index++; // }
    if (!cases.containsKey('other')) fail('a plural without "other"');
    return _Plural(name, cases);
  }

  String _selector() {
    final start = index;
    while (index < source.length && !' \t\n{}'.contains(source[index])) {
      index++;
    }
    if (start == index) fail('a plural case without a name');
    return source.substring(start, index);
  }

  String _word() {
    final start = index;
    while (index < source.length &&
        RegExp(r'[A-Za-z0-9_]').hasMatch(source[index])) {
      index++;
    }
    return source.substring(start, index);
  }

  void _space() {
    while (index < source.length && ' \t\n'.contains(source[index])) {
      index++;
    }
  }

  bool _peek(String char) => index < source.length && source[index] == char;

  void _expect(String char) {
    if (!_peek(char)) fail('expected "$char"');
    index++;
  }
}

bool _hasPlural(List<_Node> nodes) => nodes.any((node) => node is _Plural);

Iterable<String> _names(List<_Node> nodes) sync* {
  for (final node in nodes) {
    switch (node) {
      case _Ref(:final name):
        yield name;
      case _Plural(:final name, :final cases):
        yield name;
        for (final body in cases.values) {
          yield* _names(body);
        }
      case _Text() || _Hash():
        break;
    }
  }
}

// One listed key ---------------------------------------------------------------

enum _ArgType { string, int }

class _Arg {
  _Arg(this.name, this.type);
  final String name;
  final _ArgType type;
}

class _Entry {
  _Entry(this.key, this.english, this.description, this.args);

  final String key;
  final String english;
  final String description;

  /// In the order the template declares them, then the order they appear:
  /// argument N is `%N$…` in every locale.
  final List<_Arg> args;

  static _Entry read(String key, Map<String, Object?> en, String typeName) {
    final english = en[key]! as String;
    final meta = en['@$key'];
    final description = meta is Map ? meta['description'] : null;
    if (description is! String || description.trim().isEmpty) {
      throw StringsException('$key (en): no @$key description.');
    }
    final nodes = _parse(english, key, 'en');
    final pluralNames = {
      for (final node in nodes)
        if (node is _Plural) node.name,
    };
    final declared = <String, String?>{};
    final placeholders = (meta! as Map)['placeholders'];
    if (placeholders is Map) {
      for (final MapEntry(key: name, value: spec) in placeholders.entries) {
        declared[name as String] = spec is Map ? spec['type'] as String? : null;
        if (spec is Map && spec['format'] != null) {
          throw StringsException(
            '$key: placeholder "$name" has a format '
            '("${spec['format']}"), which tool/generate_ios_strings.dart '
            'does not write for iOS.',
          );
        }
      }
    }
    final order = [...declared.keys];
    for (final name in _names(nodes)) {
      if (!order.contains(name)) order.add(name);
    }
    final args = [
      for (final name in order)
        _Arg(name, switch (declared[name]) {
          'int' => _ArgType.int,
          null when pluralNames.contains(name) => _ArgType.int,
          null || 'String' || 'Object' => _ArgType.string,
          final other => throw StringsException(
            '$key: placeholder "$name" is typed $other, which '
            'tool/generate_ios_strings.dart does not write for iOS '
            '(String and int only).',
          ),
        }),
    ];
    for (final name in pluralNames) {
      if (args.firstWhere((arg) => arg.name == name).type != _ArgType.int) {
        throw StringsException('$key: plural "$name" is not an int.');
      }
    }
    return _Entry(key, english, description.trim(), args);
  }

  /// Every name a locale's message uses is one the template has.
  void validate(List<_Node> nodes, String locale) {
    for (final name in _names(nodes)) {
      if (!args.any((arg) => arg.name == name)) {
        throw StringsException(
          '$key ($locale): uses "{$name}", which app_en.arb does not.',
        );
      }
    }
    for (final plural in nodes.whereType<_Plural>()) {
      if (args[position(plural.name) - 1].type != _ArgType.int) {
        throw StringsException(
          '$key ($locale): plural "${plural.name}" is not an int.',
        );
      }
    }
  }

  int position(String name) => args.indexWhere((arg) => arg.name == name) + 1;

  String specifier(String name) {
    final arg = args[position(name) - 1];
    return '%${position(name)}\$${arg.type == _ArgType.int ? 'ld' : '@'}';
  }
}

// Apple formats ----------------------------------------------------------------

String _plainText(List<_Node> nodes) =>
    nodes.map((node) => (node as _Text).text).join();

/// A format string: `%` doubled, placeholders positional. Inside a plural's
/// case, `#` is that plural's number.
String _format(
  List<_Node> nodes,
  _Entry entry,
  String locale, {
  required _Plural? inPlural,
}) {
  final out = StringBuffer();
  for (final node in nodes) {
    switch (node) {
      case _Text(:final text):
        out.write(text.replaceAll('%', '%%'));
      case _Ref(:final name):
        out.write(entry.specifier(name));
      case _Hash():
        out.write(entry.specifier(inPlural!.name));
      case _Plural(:final name):
        out.write('%${entry.position(name)}\$#@${_variable(node, nodes)}@');
    }
  }
  return out.toString();
}

/// The variable for a plural: its argument's name and its place
/// among the message's plurals, so no two plurals of a message share one
/// (`n` twice and `n1` once give `n_1`, `n_2` and `n1_3`).
String _variable(_Plural plural, List<_Node> siblings) =>
    '${plural.name}_${siblings.whereType<_Plural>().toList().indexOf(plural) + 1}';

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

void _checkNames(List<_Entry> entries, String typeName) {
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
  List<_Entry> entries,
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
            '${arg.type == _ArgType.int ? 'Int' : 'String'}',
    ].join(', ');
    final values = [
      for (final (i, arg) in entry.args.indexed)
        arg.type == _ArgType.int ? 'a${i + 1}' : 'a${i + 1} as NSString',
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
    final arbs = <String, Map<String, Object?>>{};
    for (final entity in Directory('$root/$arbDir').listSync()) {
      final name = entity.uri.pathSegments.last;
      final match = RegExp(r'^app_(.+)\.arb$').firstMatch(name);
      if (entity is! File || match == null) continue;
      arbs[match[1]!] =
          jsonDecode(entity.readAsStringSync()) as Map<String, Object?>;
    }
    final generated = generateStrings(
      StringsInput(
        arbs: arbs,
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
