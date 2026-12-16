/// The arguments of Open WebUI's `render_visualization` tool (0.13.4+), read
/// as its web client reads them (`src/lib/utils/visualizations/arguments.ts`
/// in Open WebUI 0.14.0): once complete, and while they still stream.
library;

import 'dart:convert';

import 'package:meta/meta.dart';

/// The most HTML a visualization may hold, in UTF-8 bytes, as the server and
/// the web client both limit it.
const int kVisualizationMaxHtmlBytes = 256 * 1024;

/// The most characters of streamed arguments the decoder reads before it
/// calls them malformed.
const int _maxArgumentChars = 2 * 1024 * 1024;

/// Complete, valid arguments.
@immutable
final class VisualizationArguments {
  const VisualizationArguments({
    required this.title,
    required this.html,
    required this.chartjs,
  });

  final String title;
  final String html;

  /// The model asked for Chart.js (`libraries: ["chartjs"]`).
  final bool chartjs;
}

/// [raw] read as `parseVisualizationArguments` reads it: a JSON object (or
/// its text) with a title of 1 to 160 characters once trimmed, non-blank
/// HTML of at most [kVisualizationMaxHtmlBytes], and no library but Chart.js.
/// Null for anything else.
VisualizationArguments? parseVisualizationArguments(Object? raw) {
  Object? value = raw;
  if (raw is String) {
    try {
      value = jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }
  if (value is! Map) return null;
  final title = value['title'];
  final html = value['html'];
  final libraries = value['libraries'];
  if (title is! String) return null;
  final trimmedTitle = title.trim();
  if (trimmedTitle.isEmpty || trimmedTitle.runes.length > 160) return null;
  if (html is! String ||
      html.trim().isEmpty ||
      utf8.encode(html).length > kVisualizationMaxHtmlBytes) {
    return null;
  }
  if (libraries != null &&
      (libraries is! List ||
          libraries.length > 1 ||
          libraries.any((library) => library != 'chartjs'))) {
    return null;
  }
  return VisualizationArguments(
    title: title,
    html: html,
    chartjs: libraries is List && libraries.isNotEmpty,
  );
}

/// What a [StringFieldDecoder] has read so far.
typedef DecodedStringFields = ({Map<String, String> values, bool malformed});

/// Reads named string values at the root of a JSON object while its text
/// still streams, as Open WebUI's `createStringFieldDecoder` does: a value
/// that is still being written is exposed only for [partialNames]; nothing
/// incomplete is repaired; anything that cannot become a JSON object is
/// malformed.
///
/// Each [update] takes the whole text so far. When it extends the previous
/// text the decoder carries on from where it stopped; otherwise it starts
/// again.
final class StringFieldDecoder {
  StringFieldDecoder(this.names, {List<String>? partialNames})
    : partialNames = partialNames ?? names;

  final List<String> names;
  final List<String> partialNames;

  String _previous = '';
  int _cursor = 0;
  String _key = '';
  final StringBuffer _value = StringBuffer();
  final List<String> _stack = <String>[];
  _Stage _stage = _Stage.key;
  _StringRole? _stringRole;
  bool _started = false;
  bool _ended = false;
  bool _malformed = false;
  final Map<String, String> _fields = <String, String>{};
  final Set<String> _keys = <String>{};

  static final RegExp _whitespace = RegExp(r'\s');
  static final RegExp _hex4 = RegExp(r'^[\da-f]{4}$', caseSensitive: false);
  static final RegExp _scalar = RegExp(
    r'(?:true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)(?=\s*[,}])',
  );
  static const Map<String, String> _escapes = <String, String>{
    '"': '"',
    r'\': r'\',
    '/': '/',
    'b': '\b',
    'f': '\f',
    'n': '\n',
    'r': '\r',
    't': '\t',
  };

  void reset() {
    _previous = '';
    _cursor = 0;
    _key = '';
    _value.clear();
    _stack.clear();
    _stage = _Stage.key;
    _stringRole = null;
    _started = false;
    _ended = false;
    _malformed = false;
    _fields.clear();
    _keys.clear();
  }

  DecodedStringFields update(String snapshot) {
    if (!snapshot.startsWith(_previous)) reset();
    _previous = snapshot;
    if (snapshot.length > _maxArgumentChars) _malformed = true;
    while (_cursor < snapshot.length && !_malformed) {
      final c = snapshot[_cursor];
      final role = _stringRole;
      if (role != null) {
        if (c == '"') {
          if (role == _StringRole.key) {
            _key = _value.toString();
            if (!_keys.add(_key)) {
              _malformed = true;
              break;
            }
            _stage = _Stage.colon;
          } else if (role == _StringRole.value) {
            if (names.contains(_key)) _fields[_key] = _value.toString();
            _stage = _Stage.comma;
          }
          _stringRole = null;
          _cursor++;
          continue;
        }
        if (c.codeUnitAt(0) < 32) {
          _malformed = true;
          break;
        }
        var decoded = c;
        if (c == r'\') {
          if (_cursor + 1 >= snapshot.length) break;
          final escape = snapshot[_cursor + 1];
          if (escape == 'u') {
            if (_cursor + 6 > snapshot.length) break;
            final hex = snapshot.substring(_cursor + 2, _cursor + 6);
            if (!_hex4.hasMatch(hex)) {
              _malformed = true;
              break;
            }
            decoded = String.fromCharCode(int.parse(hex, radix: 16));
            _cursor += 6;
          } else {
            final mapped = _escapes[escape];
            if (mapped == null) {
              _malformed = true;
              break;
            }
            decoded = mapped;
            _cursor += 2;
          }
        } else {
          _cursor++;
        }
        if (role != _StringRole.skip) _value.write(decoded);
        continue;
      }
      if (_whitespace.hasMatch(c)) {
        _cursor++;
        continue;
      }
      if (_ended) {
        _malformed = true;
        break;
      }
      if (!_started) {
        if (c != '{') {
          _malformed = true;
          break;
        }
        _started = true;
        _stack.add(c);
        _cursor++;
        continue;
      }
      if (c == '"') {
        final nextRole = _stack.length == 1
            ? switch (_stage) {
                _Stage.key => _StringRole.key,
                _Stage.value => _StringRole.value,
                _ => null,
              }
            : _StringRole.skip;
        if (nextRole == null) {
          _malformed = true;
          break;
        }
        _stringRole = nextRole;
        _value.clear();
        _cursor++;
        continue;
      }
      if (_stack.length == 1) {
        if (c == ':' && _stage == _Stage.colon) {
          _stage = _Stage.value;
          _cursor++;
          continue;
        }
        if (c == ',' && _stage == _Stage.comma) {
          _stage = _Stage.key;
          _cursor++;
          continue;
        }
        if (c == '}' && (_stage == _Stage.comma || _stage == _Stage.key)) {
          _stack.removeLast();
          _ended = true;
          _cursor++;
          continue;
        }
        if (_stage != _Stage.value || names.contains(_key)) {
          _malformed = true;
          break;
        }
        if (c != '[' && c != '{') {
          final match = _scalar.matchAsPrefix(snapshot, _cursor);
          if (match == null) break;
          _cursor += match.group(0)!.length;
          _stage = _Stage.comma;
          continue;
        }
        _stage = _Stage.comma;
      }
      if (c == '[' || c == '{') {
        _stack.add(c);
      } else if (c == ']' || c == '}') {
        final open = _stack.isEmpty ? null : _stack.removeLast();
        if (open != (c == ']' ? '[' : '{')) {
          _malformed = true;
          break;
        }
      }
      _cursor++;
    }
    final values = Map<String, String>.of(_fields);
    if (_stringRole == _StringRole.value && partialNames.contains(_key)) {
      values[_key] = _withoutTrailingHighSurrogate(_value.toString());
    }
    return (values: values, malformed: _malformed);
  }
}

enum _Stage { key, colon, value, comma }

enum _StringRole { key, value, skip }

String _withoutTrailingHighSurrogate(String value) {
  if (value.isEmpty) return value;
  final last = value.codeUnitAt(value.length - 1);
  return last >= 0xD800 && last <= 0xDBFF
      ? value.substring(0, value.length - 1)
      : value;
}

/// What streamed visualization arguments hold so far.
typedef DecodedVisualizationArguments = ({
  String? title,
  String html,
  bool malformed,
});

/// Reads a `render_visualization` call's title and HTML while its arguments
/// stream, as `createVisualizationArgumentDecoder` does: HTML that is
/// malformed or past [kVisualizationMaxHtmlBytes] reads as none.
final class VisualizationArgumentDecoder {
  final StringFieldDecoder _decoder = StringFieldDecoder(const [
    'title',
    'html',
  ]);

  void reset() => _decoder.reset();

  DecodedVisualizationArguments update(String snapshot) {
    final (:values, :malformed) = _decoder.update(snapshot);
    final html = values['html'] ?? '';
    final invalid =
        malformed || utf8.encode(html).length > kVisualizationMaxHtmlBytes;
    return (
      title: values['title'],
      html: invalid ? '' : html,
      malformed: invalid,
    );
  }
}
