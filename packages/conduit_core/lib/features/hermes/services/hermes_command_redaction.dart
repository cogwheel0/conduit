import 'dart:math' show min;

import 'package:collection/collection.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';

/// What hides the credentials of a command somebody is asked to allow, and
/// shows the command around them: what stands after a header's credential runs,
/// too. Elsewhere (`redactCredentialLabels`) the whole line goes.
///
/// Where a credential ends is read by the shell's quoting. Where that does not
/// tell, the rest of the line is hidden as elsewhere, and never the next one.
const List<CredentialPass> hermesCommandCredentials = [
  _headers,
  _labels,
  _bearers,
  _urlPasswords,
  _flags,
];

List<CredentialSpan> _headers(String text) {
  final spans = <CredentialSpan>[];
  final shell = _Shell(text);
  for (final match in _header.allMatches(text)) {
    if (spans.isNotEmpty && match.start < spans.last.end) continue;
    final value = match.end;
    if (value == text.length || _lineBreaks.contains(text[value])) {
      // A credential on the line after its label, where it is plainly one.
      if (_nextLine.matchAsPrefix(text, value) case final next?) {
        spans.add((
          start: value + next[1]!.length,
          end: next.end,
          written: _marker,
        ));
      }
      continue;
    }
    if (_isMarked(text, value)) continue;
    final keyQuoted = match[2]!.isNotEmpty;
    final name = match[1]!;
    final credential = shell.credential(
      match.start,
      value,
      keyQuoted: keyQuoted,
      assigned: match[3] == '=',
      isCookie: name.toLowerCase().contains('cookie'),
    );
    if (credential case (:final start, :final end)) {
      if (start < end && !_isMarked(text, start)) {
        spans.add((start: start, end: end, written: _marker));
      }
      continue;
    }
    // `{"Authorization": token}`: a name, as elsewhere.
    if (keyQuoted) continue;
    spans.add((
      start: match.start,
      end: _lineEnd(text, value),
      written: '$name: $_marker',
    ));
  }
  return spans;
}

List<CredentialSpan> _labels(String text) {
  final spans = <CredentialSpan>[];
  final shell = _Shell(text);
  for (final match in _assignment.allMatches(text)) {
    final value =
        match.start +
        match[1]!.length +
        match[2]!.length +
        match[3]!.length +
        1 +
        match[4]!.length;
    if (_isMarked(text, value)) continue;
    final quoted = text[value] == '"' || text[value] == "'";
    var end = quoted ? match.end : shell.valueEnd(value, match.end);
    if (text[value] != "'") end = _beforeSubstitution(text, value, end);
    if (end <= value + (quoted ? 1 : 0)) continue;
    spans.add((
      start: match.start,
      end: end,
      written: '${match[1]}${match[2]}: $_marker',
    ));
  }
  return spans;
}

List<CredentialSpan> _bearers(String text) => [
  for (final match in _bearer.allMatches(text))
    (start: match.start, end: match.end, written: 'Bearer $_marker'),
];

List<CredentialSpan> _urlPasswords(String text) {
  final spans = <CredentialSpan>[];
  final shell = _Shell(text);
  for (final match in _urlPassword.allMatches(text)) {
    if (_isMarked(text, match.start)) continue;
    final end = _beforeSubstitution(
      text,
      match.start,
      shell.valueEnd(match.start, match.end),
    );
    if (end > match.start) {
      spans.add((start: match.start, end: end, written: _marker));
    }
  }
  return spans;
}

/// [end], or where what stands from [start] runs a command in place of a
/// credential, which is to be read.
int _beforeSubstitution(String text, int start, int end) {
  // One more character: a word ends between the two of `$(`.
  final runs = text
      .substring(start, min(end + 1, text.length))
      .indexOf(_substitution);
  return runs < 0 ? end : start + runs;
}

List<CredentialSpan> _flags(String text) {
  final spans = <CredentialSpan>[];
  void hide(RegExp pattern, int? Function(String value) from) {
    for (final match in pattern.allMatches(text)) {
      final word = _word.matchAsPrefix(text, match.end);
      if (word == null) continue;
      var value = word[0]!;
      var start = match.end;
      final quote = value[0];
      final quoted =
          value.length > 1 &&
          (quote == '"' || quote == "'") &&
          value.indexOf(quote, 1) == value.length - 1;
      if (quoted) {
        value = value.substring(1, value.length - 1);
        start++;
      }
      // A reference names a credential and holds none, and what it runs is
      // to be read.
      if (value.contains(r'$') || value.contains('`')) continue;
      final at = from(value);
      if (at == null || at >= value.length) continue;
      if (_isMarked(value, at)) continue;
      spans.add((
        start: start + at,
        end: start + value.length,
        written: _marker,
      ));
    }
  }

  hide(_secretFlag, (value) => value.startsWith('-') ? null : 0);
  hide(_secretVariable, (value) => _number.hasMatch(value) ? null : 0);
  if (_requests.hasMatch(text)) {
    hide(_userFlag, (value) {
      final colon = value.indexOf(':');
      return colon < 0 || _userAndGroup.hasMatch(value) ? null : colon + 1;
    });
    // A name without `=` is the file the cookies are in.
    hide(_cookieFlag, (value) => value.contains('=') ? 0 : null);
  }
  spans.sort((a, b) => a.start.compareTo(b.start));
  var end = 0;
  return [
    for (final span in spans)
      if (span.start >= end)
        (start: span.start, end: end = span.end, written: _marker),
  ];
}

const _marker = '[REDACTED]';

bool _isMarked(String text, int at) => text.startsWith(_marker, at);

/// Where [value] is in [sorted], or -1.
int _indexIn(List<int> sorted, int value) {
  final at = lowerBound(sorted, value);
  return at < sorted.length && sorted[at] == value ? at : -1;
}

final _lineBreak = RegExp(r'[\r\n]');

int _lineEnd(String text, int from) {
  final at = text.indexOf(_lineBreak, from);
  return at < 0 ? text.length : at;
}

const _lineBreaks = '\r\n';

/// A label and its value on one line.
final _assignment = credentialAssignment(keepLines: true);

final _substitution = RegExp(r'\$\(|`');

final _nextLine = RegExp(
  r'(\s*)(?:bearer|basic)[ \t]+[A-Za-z0-9._~+/=-]+',
  caseSensitive: false,
);

/// The headers that hold a credential, anywhere, and any that is named for one
/// where it is handed to a command as a header.
final _header = RegExp(
  r'(\b(?:proxy-authorization|authorization|set-cookie|cookie)\b'
  r'''|(?<=(?:-H|--header)(?:=|\s{0,4})(?:[\\$]?["'])?)'''
  r'[\w-]{0,60}?(?:token|secret|key|auth|password|credential|session|signature)'
  r'[\w-]{0,60})'
  r'''((?:\\?["'])?)[ \t]*([:=])[ \t]*''',
  caseSensitive: false,
);

final _bearer = RegExp(
  r'\bbearer(?:[ \t]|\\ )+[A-Za-z0-9._~+/=-]+',
  caseSensitive: false,
);

/// The password in `https://name:password@host`.
final _urlPassword = RegExp(
  r'''(?<=(?<![a-z0-9+.-])[a-z][a-z0-9+.-]{0,15}://[^\s/?#'"@:]{0,256}:)'''
  r'''[^\s/?#'"]+(?=@)''',
  caseSensitive: false,
);

final _secretFlag = RegExp(
  r'(?<=\s)(?:--?(?:password|passwd|passphrase|token|auth-token|access-token|'
  r'api-key|apikey|secret|client-secret|secret-key|access-key|oauth2-bearer|'
  r'bearer)(?:=|[ \t]+)|(?<=\bsshpass\s)-p[ \t]*)',
  caseSensitive: false,
);

final _secretVariable = RegExp(
  r'(?<![A-Za-z0-9_])[A-Z0-9_]{0,60}'
  r'(?:TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|ACCESS_KEY|PRIVATE_KEY)'
  r'[A-Z0-9_]{0,40}=',
);

final _requests = RegExp(r'\b(?:curl|https?|xh|wget)\b');
final _userFlag = RegExp(
  r'(?<=\s)(?:(?:-u|-U|-a)[ \t]*|(?:--user|--proxy-user|--auth)(?:=|[ \t]+))',
);
final _cookieFlag = RegExp(r'(?<=\s)(?:-b[ \t]*|--cookie(?:=|[ \t]+))');
final _number = RegExp(r'^\d+$');
final _userAndGroup = RegExp(r'^\d+:\d+$');

/// One word of a command, with what is quoted or escaped in it.
final _word = RegExp(
  r'''(?:\\.|"(?:\\.|[^"\\])*"|'[^']*'|[^\s"'|;&<>()\\])+''',
);

/// Schemes followed by one credential without a space in it.
final _singleScheme = RegExp(
  r'^(?:bearer|basic|token|negotiate|ntlm|apikey|api-key)$',
  caseSensitive: false,
);
final _mayBeScheme = RegExp(r'^[A-Za-z][A-Za-z0-9-]{0,23}$');
final _startsWithScheme = RegExp(
  r'^(?:bearer|basic|token)(?:\\ |$)',
  caseSensitive: false,
);

typedef _Quoted = ({int open, int close});

/// A command's text by its quotes, as far as they can be told ([_lost]).
final class _Shell {
  _Shell(this._text, [this._depth = 0]) {
    _read();
  }

  final String _text;
  final int _depth;
  final List<_Quoted> _quoted = [];

  /// The commands in quotes that were read, by where the quote opens.
  final Map<int, (_Shell, List<int>)> _inner = {};

  /// From here on what is quoted is not known.
  late int _lost = _text.length;

  void _read() {
    final text = _text;
    var at = 0;
    while (at < text.length) {
      switch (text[at]) {
        case r'\':
          at += 2;
        case '#' when at == 0 || _beforeWord.contains(text[at - 1]):
          at = _lineEnd(text, at);
        case '`':
          _lost = at;
          return;
        case '<' when text.startsWith('<<<', at):
          at += 3;
        case '<' when text.startsWith('<<', at):
          _lost = at;
          return;
        case "'" || '"':
          final close = at > 0 && text[at - 1] == r'$' ? -1 : _close(at);
          if (close < 0) {
            _lost = at;
            return;
          }
          _quoted.add((open: at, close: close));
          at = close + 1;
        default:
          at++;
      }
    }
  }

  static const _beforeWord = ' \t\r\n;|&(';

  /// Where the quote opened at [open] closes, or -1: also where a command
  /// stands in it, whose own quotes are others.
  int _close(int open) {
    final text = _text;
    if (text[open] == "'") return text.indexOf("'", open + 1);
    for (var at = open + 1; at < text.length; at++) {
      switch (text[at]) {
        case r'\':
          at++;
        case '"':
          return at;
        case '`':
          return -1;
        case r'$'
            when text.startsWith('(', at + 1) ||
                text.startsWith('{', at + 1) &&
                    _plainReference.matchAsPrefix(text, at) == null:
          return -1;
      }
    }
    return -1;
  }

  static final _plainReference = RegExp(r'\$\{\w+\}');

  _Quoted? _around(int at) {
    var low = 0;
    var high = _quoted.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      final it = _quoted[middle];
      if (at <= it.open) {
        high = middle;
      } else if (at > it.close) {
        low = middle + 1;
      } else {
        return it;
      }
    }
    return null;
  }

  /// The credential after the header named at [label], whose value starts at
  /// [value]. Null where its end can't be told.
  ({int start, int end})? credential(
    int label,
    int value, {
    required bool keyQuoted,
    required bool assigned,
    required bool isCookie,
  }) {
    if (value > _lost) return null;
    final around = _around(label);
    if (around == null) {
      // Beside a quote that does not hold it, the quotes are not what they look
      // like.
      return keyQuoted ||
              isCookie && !assigned ||
              label > 0 && '"\''.contains(_text[label - 1])
          ? null
          : _unquoted(value, assigned: assigned);
    }
    if (around.open == label - 1) {
      if (!keyQuoted) return _whole(value, around.close);
      final own = _around(value + 1);
      return own == null || own.open != value
          ? null
          : _whole(value + 1, own.close);
    }
    if (_depth > 1) return null;
    // A command in quotes (`bash -c "…"`): by its own.
    final (inner, at) = _inner[around.open] ??= _within(around);
    final from = _indexIn(at, label);
    final start = _indexIn(at, value);
    if (from < 0 || start < 0) return null;
    final found = inner.credential(
      from,
      start,
      keyQuoted: keyQuoted,
      assigned: assigned,
      isCookie: isCookie,
    );
    if (found == null) return null;
    // One that ends as the command does ends there only if its quote does.
    if (inner._text.substring(found.end).trim().isEmpty &&
        !_closes(around.close)) {
      return null;
    }
    return (start: at[found.start], end: at[found.end]);
  }

  /// [start] up to the closing quote at [close], if the quote is what it looks
  /// like: the word ends with it, on the same line.
  ({int start, int end})? _whole(int start, int close) {
    if (start > close) return null;
    if (_text.substring(start, close).contains(_lineBreak)) return null;
    return _closes(close) ? (start: start, end: close) : null;
  }

  /// Whether the word ends with the quote at [close].
  bool _closes(int close) =>
      close + 1 >= _text.length || _afterQuote.contains(_text[close + 1]);

  static const _afterQuote = ' \t\r\n;|&()<>,]}';

  ({int start, int end})? _unquoted(int value, {required bool assigned}) {
    final first = _wordEnd(value);
    if (first == null) return null;
    final word = _text.substring(value, first);
    final spaced = value > 0 && ' \t'.contains(_text[value - 1]);
    // The next word on the line, if it has one.
    ({int start, int end})? next(int from) {
      var at = from;
      while (at < _text.length && ' \t'.contains(_text[at])) {
        at++;
      }
      final end = at == from ? null : _wordEnd(at);
      return end == null || end == at ? null : (start: at, end: end);
    }

    if (_singleScheme.hasMatch(word)) {
      final credential = next(first);
      return credential == null && !_endsAt(first)
          ? null
          : (start: value, end: credential?.end ?? first);
    }
    // `Authorization:*** Bearer\ …`: a mask that parted the two.
    if (next(first) case (:final start, :final end)
        when _startsWithScheme.hasMatch(_text.substring(start, end))) {
      return (
        start: value,
        end: _singleScheme.hasMatch(_text.substring(start, end))
            ? next(end)?.end ?? end
            : end,
      );
    }
    if (word.startsWith('"') || word.startsWith("'") || _endsAt(first)) {
      return (start: value, end: first);
    }
    // More follows it: a scheme, or half a masked value, is not all of it.
    return (assigned || !spaced) &&
            !_mayBeScheme.hasMatch(word) &&
            !word.startsWith('***')
        ? (start: value, end: first)
        : null;
  }

  bool _endsAt(int at) {
    while (at < _text.length && ' \t'.contains(_text[at])) {
      at++;
    }
    return at >= _text.length || '\r\n;|&)'.contains(_text[at]);
  }

  /// Where the unquoted word at [from] ends; null where it runs a command, or
  /// its quotes can't be told.
  int? _wordEnd(int from) {
    var at = from;
    while (at < _text.length) {
      if (at >= _lost) return null;
      final char = _text[at];
      if (char == r'\') {
        at += 2;
      } else if (char == '"' || char == "'") {
        final quoted = _around(at + 1);
        // In a comment it opens nothing.
        if (quoted == null || quoted.open != at) return null;
        at = quoted.close + 1;
      } else if (char == r'$' && _text.startsWith('(', at + 1)) {
        return null;
      } else if (' \t\r\n;|&()<>'.contains(char)) {
        return at;
      } else {
        at++;
      }
    }
    return _text.length;
  }

  /// Where the value at [value] ends, which is taken to end at [end] by its
  /// characters: with the quotes around it or, outside any, where a command's
  /// word does.
  int valueEnd(int value, int end) {
    if (value >= _lost) return end;
    final around = _around(value);
    if (around != null) return end > around.close ? around.close : end;
    for (var at = value; at < end && at < _lost; at++) {
      switch (_text[at]) {
        case r'\':
          at++;
        case ';' || '|' || '&' || '<' || '>' || '(' || ')':
          return at;
      }
    }
    return end;
  }

  /// What stands in [quoted], as the command it is given to reads it, and where
  /// each character of that is here.
  (_Shell, List<int>) _within(_Quoted quoted) {
    final escapes = _text[quoted.open] == '"';
    final text = StringBuffer();
    final from = <int>[];
    for (var at = quoted.open + 1; at < quoted.close; at++) {
      from.add(at);
      if (escapes && _text[at] == r'\' && r'\"$`'.contains(_text[at + 1])) at++;
      text.write(_text[at]);
    }
    from.add(quoted.close);
    return (_Shell(text.toString(), _depth + 1), from);
  }
}
