// Reads the app's ARB files for the string generators
// (tool/generate_ios_strings.dart, tool/generate_ios_app_strings.dart,
// tool/generate_android_strings.dart, tool/generate_core_strings.dart): the
// files of a folder, a list of keys, and the ICU subset they can write the way
// Flutter's own localizations read it.
//
// The subset: plain text, `{name}` placeholders typed String or int (untyped
// ones are strings), and `plural` with CLDR categories, `=0` and `#`.
// The core also emits `=1` as `one` just like Flutter.
// Anything else in a listed key (`select`, a double or a date
// placeholder, a nested plural) is refused with the key's name.
import 'dart:convert';
import 'dart:io';

/// A listed key a generator cannot write, or a missing one.
class StringsException implements Exception {
  StringsException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Who reads the messages, for what a refusal says: the generator's path
/// and what it writes for (`iOS`, `the core`).
class ArbTarget {
  const ArbTarget({
    required this.tool,
    required this.name,
    this.singularSelector = false,
  });
  final bool singularSelector;
  final String tool;
  final String name;
}

/// The ARB files of [directory] by locale as their names have it (`en`,
/// `zh_Hant`): every `app_<locale>.arb`.
Map<String, Map<String, Object?>> readArbDirectory(String directory) {
  final arbs = <String, Map<String, Object?>>{};
  for (final entity in Directory(directory).listSync()) {
    final name = entity.uri.pathSegments.last;
    final match = RegExp(r'^app_(.+)\.arb$').firstMatch(name);
    if (entity is! File || match == null) continue;
    arbs[match[1]!] =
        jsonDecode(entity.readAsStringSync()) as Map<String, Object?>;
  }
  return arbs;
}

/// The keys in a keys file: one per line, `#` starts a comment.
List<String> parseKeyList(String text) => [
  for (final line in const LineSplitter().convert(text))
    if (line.split('#').first.trim() case final key when key.isNotEmpty) key,
];

/// [locales] with English, the template, first and the rest by name.
List<String> orderedLocales(Iterable<String> locales) =>
    locales.toList()
      ..sort((a, b) => a == 'en' ? -1 : (b == 'en' ? 1 : a.compareTo(b)));

/// Checks that [keys] can be generated from [arbs] at all: there is a
/// template, keys are listed, none twice, and each is in every locale.
/// [keysFile] is named in what a missing key says.
void checkListedKeys(
  Map<String, Map<String, Object?>> arbs,
  List<String> keys, {
  required String keysFile,
  required ArbTarget target,
}) {
  if (arbs['en'] == null) {
    throw StringsException('No app_en.arb: it is the template.');
  }
  if (keys.isEmpty) throw StringsException('No keys are listed.');
  final seen = <String>{};
  for (final key in keys) {
    if (!seen.add(key)) throw StringsException('"$key" is listed twice.');
  }
  final missing = <String>[
    for (final key in keys)
      for (final locale in orderedLocales(arbs.keys))
        if (arbs[locale]![key] is! String) '$key ($locale)',
  ];
  if (missing.isNotEmpty) {
    throw StringsException(
      'Listed keys missing from the ARB files: ${missing.join(', ')}. '
      'Rename or remove them in $keysFile as well, then '
      'run `dart ${target.tool}`.',
    );
  }
}

// ICU subset ------------------------------------------------------------------

sealed class MessageNode {}

class MessageText extends MessageNode {
  MessageText(this.text);
  final String text;
}

class MessageRef extends MessageNode {
  MessageRef(this.name);
  final String name;
}

/// `#` inside a plural: the plural's number.
class MessageHash extends MessageNode {}

class MessagePlural extends MessageNode {
  MessagePlural(this.name, this.cases);
  final String name;

  /// CLDR category (`zero`, `one`, …, `other`) → its message. `=0` is
  /// `zero`.
  final Map<String, List<MessageNode>> cases;
}

const List<String> pluralCategories = [
  'zero',
  'one',
  'two',
  'few',
  'many',
  'other',
];

List<MessageNode> parseMessage(
  String message,
  String key,
  String locale,
  ArbTarget target,
) {
  final parser = _Parser(message, key, locale, target);
  final nodes = parser.message(inPlural: false);
  if (parser.index != message.length) parser.fail('unmatched "}"');
  return nodes;
}

class _Parser {
  _Parser(this.source, this.key, this.locale, this.target);
  final String source;
  final String key;
  final String locale;
  final ArbTarget target;
  int index = 0;

  Never fail(String why) => throw StringsException(
    '$key ($locale): $why, at ${index + 1} in "$source". '
    '${target.tool} cannot write it for ${target.name}.',
  );

  List<MessageNode> message({required bool inPlural}) {
    final nodes = <MessageNode>[];
    final text = StringBuffer();
    void flush() {
      if (text.isEmpty) return;
      nodes.add(MessageText(text.toString()));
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
        nodes.add(MessageHash());
        index++;
      } else {
        text.write(char);
        index++;
      }
    }
    flush();
    return nodes;
  }

  MessageNode _argument() {
    index++; // {
    final name = _word();
    if (name.isEmpty) fail('an argument without a name');
    _space();
    if (_peek('}')) {
      index++;
      return MessageRef(name);
    }
    _expect(',');
    _space();
    final kind = _word();
    if (kind != 'plural') {
      fail('"$kind" arguments are not supported (only plain and plural)');
    }
    _space();
    _expect(',');
    final cases = <String, List<MessageNode>>{};
    while (true) {
      _space();
      if (_peek('}')) break;
      final selector = _selector();
      final category = switch (selector) {
        '=0' => 'zero',
        '=1' when target.singularSelector => 'one',
        _ when pluralCategories.contains(selector) => selector,
        _ => fail(
          'plural case "$selector" is not written for ${target.name} (use a '
          'CLDR category, or =0)',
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
      if (body.any((node) => node is MessagePlural)) {
        fail('a plural inside a plural');
      }
      cases[category] = body;
      _expect('}');
    }
    index++; // }
    if (!cases.containsKey('other')) fail('a plural without "other"');
    return MessagePlural(name, cases);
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

bool hasPlural(List<MessageNode> nodes) =>
    nodes.any((node) => node is MessagePlural);

Iterable<String> messageNames(List<MessageNode> nodes) sync* {
  for (final node in nodes) {
    switch (node) {
      case MessageRef(:final name):
        yield name;
      case MessagePlural(:final name, :final cases):
        yield name;
        for (final body in cases.values) {
          yield* messageNames(body);
        }
      case MessageText() || MessageHash():
        break;
    }
  }
}

// One listed key ---------------------------------------------------------------

enum ArgType { string, int }

class MessageArg {
  MessageArg(this.name, this.type);
  final String name;
  final ArgType type;
}

class MessageEntry {
  MessageEntry(this.key, this.english, this.description, this.args);

  final String key;
  final String english;
  final String description;

  /// In the order the template declares them, then the order they appear.
  final List<MessageArg> args;

  static MessageEntry read(
    String key,
    Map<String, Object?> en,
    ArbTarget target,
  ) {
    final english = en[key]! as String;
    final meta = en['@$key'];
    final description = meta is Map ? meta['description'] : null;
    if (description is! String || description.trim().isEmpty) {
      throw StringsException('$key (en): no @$key description.');
    }
    final nodes = parseMessage(english, key, 'en', target);
    final pluralNames = {
      for (final node in nodes)
        if (node is MessagePlural) node.name,
    };
    final declared = <String, String?>{};
    final placeholders = (meta! as Map)['placeholders'];
    if (placeholders is Map) {
      for (final MapEntry(key: name, value: spec) in placeholders.entries) {
        declared[name as String] = spec is Map ? spec['type'] as String? : null;
        if (spec is Map && spec['format'] != null) {
          throw StringsException(
            '$key: placeholder "$name" has a format '
            '("${spec['format']}"), which ${target.tool} '
            'does not write for ${target.name}.',
          );
        }
      }
    }
    final order = [...declared.keys];
    for (final name in messageNames(nodes)) {
      if (!order.contains(name)) order.add(name);
    }
    final args = [
      for (final name in order)
        MessageArg(name, switch (declared[name]) {
          'int' => ArgType.int,
          null when pluralNames.contains(name) => ArgType.int,
          null || 'String' || 'Object' => ArgType.string,
          final other => throw StringsException(
            '$key: placeholder "$name" is typed $other, which '
            '${target.tool} does not write for ${target.name} '
            '(String and int only).',
          ),
        }),
    ];
    for (final name in pluralNames) {
      if (args.firstWhere((arg) => arg.name == name).type != ArgType.int) {
        throw StringsException('$key: plural "$name" is not an int.');
      }
    }
    return MessageEntry(key, english, description.trim(), args);
  }

  /// Every name a locale's message uses is one the template has.
  void validate(List<MessageNode> nodes, String locale) {
    for (final name in messageNames(nodes)) {
      if (!args.any((arg) => arg.name == name)) {
        throw StringsException(
          '$key ($locale): uses "{$name}", which app_en.arb does not.',
        );
      }
    }
    for (final plural in nodes.whereType<MessagePlural>()) {
      if (args[position(plural.name) - 1].type != ArgType.int) {
        throw StringsException(
          '$key ($locale): plural "${plural.name}" is not an int.',
        );
      }
    }
  }

  /// The place of [name] among the arguments, from 1.
  int position(String name) => args.indexWhere((arg) => arg.name == name) + 1;
}
