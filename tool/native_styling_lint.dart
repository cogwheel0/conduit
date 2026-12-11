// Holds the native iPhone screens to colours and type named by role: a
// palette colour or UIKit's semantic colours, and fonts from text styles.
//
// A colour is raw when it is written as numbers: a colour initializer whose
// components are all number literals, `#colorLiteral`, or a call named for a
// colour whose first argument is an integer literal or a hex string. A
// component that reads a value (a palette's ARGB, a bot's colour from the
// server, a mix of two colours) is data or arithmetic, not styling.
//
// A font is raw when its point size is written as a number, or when its size
// neither passes through `UIFontMetrics(forTextStyle:).scaledFont(for:)` nor
// reads a size the system scaled (`pointSize`, `scaledValue`,
// `systemFontSize`). A custom face (`UIFont(name:size:)`) is always raw.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

const _sources = 'ios/ConduitScreens/Sources';
const _allowlist = 'tool/native_styling_allowlist.yaml';

const _colourTypes = {'UIColor', 'NSColor', 'Color', 'CGColor'};
const _components = {
  'red',
  'green',
  'blue',
  'white',
  'hue',
  'saturation',
  'brightness',
  'srgbRed',
  'displayP3Red',
  'gray',
  'genericGrayGamma2_2Gray',
};
const _fontsBySize = {
  'systemFont',
  'boldSystemFont',
  'italicSystemFont',
  'monospacedSystemFont',
  'monospacedDigitSystemFont',
  'system',
};
const _sizeLabels = {'ofSize', 'size', 'fixedSize'};
final _zero = RegExp(r'^\s*0(\.0*)?\s*$');
const _conversions = {'CGFloat', 'Double', 'Float', 'Int', 'UInt32', 'UInt8'};
final _scaledSize = RegExp(r'\b(pointSize|scaledValue|systemFontSize)\b');
final _number = RegExp(
  r'\b(0x[0-9a-fA-F_]+|\d[\d_]*(\.\d[\d_]*)?([eE][+-]?\d+)?)\b',
);
final _hexString = RegExp(r'^"#?([0-9a-fA-F]{6}|[0-9a-fA-F]{8})"$');
final _call = RegExp(r'(#colorLiteral|\b[A-Za-z_]\w*)\s*\(');

/// The raw colours and fonts in [source], as their call text with its
/// whitespace collapsed, in order.
List<String> rawStyling(String source) {
  final code = _withoutAppKit(_blank(source));
  final found = <String>[];
  final scaled = <(int, int)>[];
  for (final match in _call.allMatches(code)) {
    var name = match.group(1)!;
    final open = match.end - 1;
    final close = _closing(code, open);
    if (close < 0) continue;
    final before = code.substring(0, match.start).trimRight();
    if (before.endsWith('func') || before.endsWith('init')) continue;
    // `UIFont.init(…)` is `UIFont(…)`. The owner may be an alias of a colour
    // type, so a `.init(` keeps its colour check whatever it is called.
    final dotInit = name == 'init' && before.endsWith('.');
    if (name == 'init') {
      name = _owner.firstMatch(before)?[1] ?? name;
    }
    final args = _arguments(code, source, open, close);
    String text() => source
        .substring(match.start, close + 1)
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll('( ', '(')
        .replaceAll(' )', ')');
    if (name == 'scaledFont') {
      final target = args.where((a) => a.label == 'for');
      if (target.isNotEmpty) scaled.add((target.first.start, target.first.end));
      continue;
    }
    if (name == '#colorLiteral') {
      found.add(text());
      continue;
    }
    if (_colourTypes.contains(name) || dotInit) {
      final parts = args.where((a) => _components.contains(a.label)).toList();
      if (parts.isNotEmpty && parts.every((a) => _literal(a.code))) {
        found.add(text());
        continue;
      }
    }
    if (RegExp(r'colou?r$', caseSensitive: false).hasMatch(name) &&
        args.isNotEmpty &&
        (_literal(args.first.code, integer: true) ||
            _hexString.hasMatch(args.first.source.trim()))) {
      found.add(text());
      continue;
    }
    if (name == 'UIFont' && args.any((a) => a.label == 'name')) {
      found.add(text());
      continue;
    }
    if (name == 'font' && args.isNotEmpty && _literal(args.first.code)) {
      found.add(text());
      continue;
    }
    final descriptor =
        name == 'UIFont' && args.any((a) => a.label == 'descriptor');
    final withSize = name == 'withSize';
    final bare = withSize && !before.endsWith('.');
    if (_fontsBySize.contains(name) ||
        name == 'custom' ||
        descriptor ||
        withSize) {
      final size = withSize
          ? args.take(1).where((a) => a.label == null)
          : args.where((a) => _sizeLabels.contains(a.label));
      if (size.isEmpty) continue;
      // Size 0 keeps the descriptor's size, which its text style set.
      if (descriptor && _zero.hasMatch(size.first.code)) continue;
      if (name == 'custom' || _literal(size.first.code)) {
        found.add(text());
        continue;
      }
      // A bare `withSize(x)` may be any helper; only a number says font.
      if (bare || _scaledSize.hasMatch(size.first.code)) continue;
      // Settled once every scaledFont( around it has been seen.
      found.add('\u0000${match.start}\u0000${text()}');
    }
  }
  return [
    for (final entry in found)
      if (!entry.startsWith('\u0000'))
        entry
      else if (!scaled.any((range) {
        final at = int.parse(entry.split('\u0000')[1]);
        return at >= range.$1 && at < range.$2;
      }))
        entry.split('\u0000')[2],
  ];
}

class _Argument {
  _Argument(this.label, this.code, this.source, this.start, this.end);
  final String? label;
  final String code;
  final String source;
  final int start;
  final int end;
}

List<_Argument> _arguments(String code, String source, int open, int close) {
  final result = <_Argument>[];
  var depth = 0;
  var start = open + 1;
  void add(int end) {
    final text = code.substring(start, end);
    if (text.trim().isEmpty) return;
    final label = RegExp(r'^\s*([A-Za-z_]\w*)\s*:(?!:)').firstMatch(text);
    final skip = label?.end ?? 0;
    result.add(
      _Argument(
        label?.group(1),
        text.substring(skip),
        source.substring(start + skip, end),
        start + skip,
        end,
      ),
    );
  }

  for (var i = open + 1; i < close; i++) {
    final c = code[i];
    if ('([{'.contains(c)) depth++;
    if (')]}'.contains(c)) depth--;
    if (c == ',' && depth == 0) {
      add(i);
      start = i + 1;
    }
  }
  add(close);
  return result;
}

/// Whether [expression] is made only of number literals.
bool _literal(String expression, {bool integer = false}) {
  var rest = expression;
  for (final name in _conversions) {
    rest = rest.replaceAll(RegExp('\\b$name\\b'), '');
  }
  final numbers = _number.allMatches(rest).map((m) => m.group(0)!).toList();
  if (numbers.isEmpty) return false;
  if (integer && numbers.any((n) => n.contains('.') && !n.startsWith('0x'))) {
    return false;
  }
  rest = rest.replaceAll(_number, '');
  return !RegExp(r'[A-Za-z_$"]').hasMatch(rest);
}

int _closing(String code, int open) {
  var depth = 0;
  for (var i = open; i < code.length; i++) {
    if (code[i] == '(') depth++;
    if (code[i] == ')' && --depth == 0) return i;
  }
  return -1;
}

/// [source], already through [_blank], with the lines an iPhone never
/// compiles blanked: the branch of an `#if canImport(UIKit)` that is not
/// UIKit's, which follows the Mac's conventions instead.
String _withoutAppKit(String source) {
  // Per open `#if`: whether it tests for UIKit, and whether the branch
  // being read is AppKit's.
  final open = <({bool uikit, bool appKit})>[];
  final uikit = RegExp(r'^#if\s+canImport\(UIKit\)$');
  final appKit = RegExp(
    r'^#if\s+(!canImport\(UIKit\)|os\(macOS\)|canImport\(AppKit\))$',
  );
  return source
      .split('\n')
      .map((line) {
        final directive = line.trim();
        if (directive.startsWith('#if')) {
          open.add((
            uikit: uikit.hasMatch(directive),
            appKit: appKit.hasMatch(directive),
          ));
        } else if (directive.startsWith('#else') && open.isNotEmpty) {
          open.last = (uikit: open.last.uikit, appKit: open.last.uikit);
        } else if (directive.startsWith('#endif') && open.isNotEmpty) {
          open.removeLast();
        } else if (open.any((branch) => branch.appKit)) {
          return ' ' * line.length;
        }
        return line;
      })
      .join('\n');
}

/// [source] with comments blanked and string contents (interpolations too)
/// replaced by spaces; quotes, newlines and offsets stay.
String _blank(String source) {
  final out = StringBuffer();
  var i = 0;
  final n = source.length;
  void blank(int to) {
    for (; i < to && i < n; i++) {
      out.write(source[i] == '\n' ? '\n' : ' ');
    }
  }

  while (i < n) {
    if (source.startsWith('//', i)) {
      final end = source.indexOf('\n', i);
      blank(end < 0 ? n : end);
    } else if (source.startsWith('/*', i)) {
      var depth = 0;
      var j = i;
      while (j < n) {
        if (source.startsWith('/*', j)) {
          depth++;
          j += 2;
        } else if (source.startsWith('*/', j)) {
          j += 2;
          if (--depth == 0) break;
        } else {
          j++;
        }
      }
      blank(j);
    } else if (_rawString.matchAsPrefix(source, i) case final raw?) {
      // A raw string ends at its quotes followed by as many number signs.
      final close = '${raw[2]}${raw[1]}';
      // `\#"` is a quote in the string, not its end.
      var end = source.indexOf(close, raw.end);
      while (end >= 0 && source.substring(0, end).endsWith('\\${raw[1]}')) {
        end = source.indexOf(close, end + 1);
      }
      out.write(raw[0]);
      i = raw.end;
      blank(end < 0 ? n : end);
      if (end >= 0) {
        out.write(close);
        i += close.length;
      }
    } else if (source[i] == '"') {
      final multiline = source.startsWith('"""', i);
      final quote = multiline ? '"""' : '"';
      out.write(quote);
      i += quote.length;
      var interpolation = 0;
      while (i < n) {
        if (interpolation == 0 && source.startsWith(quote, i)) break;
        if (!multiline && interpolation == 0 && source[i] == '\n') break;
        if (source[i] == r'\' && i + 1 < n) {
          if (source[i + 1] == '(') interpolation++;
          blank(i + 2);
          continue;
        }
        if (interpolation > 0) {
          // A string inside the interpolation: its brackets are text.
          if (source[i] == '"') {
            var j = i + 1;
            while (j < n && source[j] != '"' && source[j] != '\n') {
              j += source[j] == r'\' ? 2 : 1;
            }
            blank(j + 1);
            continue;
          }
          if (source[i] == '(') interpolation++;
          if (source[i] == ')') interpolation--;
        }
        blank(i + 1);
      }
      if (source.startsWith(quote, i)) {
        out.write(quote);
        i += quote.length;
      }
    } else {
      out.write(source[i]);
      i++;
    }
  }
  return out.toString();
}

final _rawString = RegExp(r'(#+)("""|")');
final _owner = RegExp(r'\b([A-Za-z_]\w*)\.$');

/// Each raw use under the screens' sources, as `path|text`, with its count.
Map<String, int> inventoryViolations(String root) {
  final counts = <String, int>{};
  final dir = Directory(p.join(root, _sources));
  if (!dir.existsSync()) return counts;
  final files =
      dir
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((f) => f.path.endsWith('.swift'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final path = p.relative(file.path, from: root).split(p.separator).join('/');
    for (final text in rawStyling(file.readAsStringSync())) {
      counts.update('$path|$text', (c) => c + 1, ifAbsent: () => 1);
    }
  }
  return counts;
}

Map<String, int> _entries(String source) {
  final document = loadYaml(source);
  if (document is! YamlMap || document['version'] != 1) {
    throw const FormatException('Invalid list schema');
  }
  final result = <String, int>{};
  for (final entry in (document['exceptions'] as YamlList?) ?? YamlList()) {
    if (entry is! YamlMap ||
        entry['path'] is! String ||
        entry['match'] is! String ||
        entry['count'] is! int ||
        (entry['count'] as int) <= 0 ||
        entry.keys.any((k) => !{'path', 'match', 'count'}.contains(k))) {
      throw FormatException('Invalid entry: $entry');
    }
    final key = '${entry['path']}|${entry['match']}';
    if (result.containsKey(key)) throw FormatException('Duplicate entry: $key');
    result[key] = entry['count'] as int;
  }
  return result;
}

/// The list must match today's uses exactly: a new use fails, and an entry
/// that no longer matches must be removed.
List<String> checkAllowlist(Map<String, int> counts, String source) {
  final Map<String, int> listed;
  try {
    listed = _entries(source);
  } on FormatException catch (e) {
    return [e.message];
  }
  return [
    for (final MapEntry(:key, :value) in listed.entries)
      if ((counts[key] ?? 0) < value)
        'Stale entry, remove or lower it: $key (${counts[key] ?? 0} < $value)',
    for (final MapEntry(:key, :value) in counts.entries)
      if (value > (listed[key] ?? 0))
        'Raw styling; name it by role instead: $key ($value > ${listed[key] ?? 0})',
  ];
}

/// The list may shrink against [baseline] but may not gain or grow entries.
List<String> checkAllowlistGrowth(String baseline, String candidate) {
  final old = _entries(baseline);
  return [
    for (final MapEntry(:key, :value) in _entries(candidate).entries)
      if (value > (old[key] ?? 0))
        'The list only shrinks: $key (${old[key] ?? 0} to $value)',
  ];
}

void main(List<String> args) {
  var root = Directory.current.path;
  var write = false;
  String? baseRef;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--root':
        root = args[++i];
      case '--base-ref':
        baseRef = args[++i];
      case '--write':
        write = true;
      default:
        throw ArgumentError('Unknown argument: ${args[i]}');
    }
  }
  final counts = inventoryViolations(root);
  final file = File(p.join(root, _allowlist));
  if (write) {
    file.writeAsStringSync(_render(counts));
    stdout.writeln('Wrote ${counts.length} entries to $_allowlist');
    return;
  }
  if (!file.existsSync()) {
    stderr.writeln('Missing list: ${file.path}');
    exitCode = 1;
    return;
  }
  final candidate = file.readAsStringSync();
  final errors = checkAllowlist(counts, candidate);
  if (errors.isEmpty && baseRef != null) {
    final previous = Process.runSync('git', [
      'show',
      '$baseRef:$_allowlist',
    ], workingDirectory: root);
    if (previous.exitCode == 0) {
      errors.addAll(checkAllowlistGrowth(previous.stdout as String, candidate));
    } else if (Process.runSync('git', [
          'rev-parse',
          '--verify',
          baseRef,
        ], workingDirectory: root).exitCode !=
        0) {
      errors.add('Invalid baseline ref: $baseRef');
    }
  }
  for (final error in errors) {
    stderr.writeln(error);
  }
  stdout.writeln(
    'native_styling: ${counts.length} listed uses; ${errors.length} errors',
  );
  if (errors.isNotEmpty) exitCode = 1;
}

String _render(Map<String, int> counts) {
  String quote(String s) => "'${s.replaceAll("'", "''")}'";
  final buffer = StringBuffer(
    '# Raw colours and fonts in ios/ConduitScreens/Sources, from before\n'
    '# tool/native_styling_lint.dart held the screens to roles. Only shrinks.\n'
    'version: 1\nexceptions:\n',
  );
  final keys = counts.keys.toList()..sort();
  if (keys.isEmpty) return '${buffer.toString().trimRight()} []\n';
  for (final key in keys) {
    final bar = key.indexOf('|');
    buffer
      ..writeln('  - path: ${key.substring(0, bar)}')
      ..writeln('    match: ${quote(key.substring(bar + 1))}')
      ..writeln('    count: ${counts[key]}');
  }
  return buffer.toString();
}
