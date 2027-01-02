import 'package:conduit_core/features/hermes/services/hermes_command_words.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';

/// What hides the credentials of a command somebody is asked to allow, and
/// shows the command around them. Elsewhere (`redactCredentialLabels`) the whole
/// line goes after a header.
///
/// A credential that shows is the smaller fault, and something that runs and is
/// hidden the greater one. So a value is hidden where the command's words tell
/// that it is one; where they don't, it is shown. Only after a header's name,
/// which says itself what follows, the rest of its line goes where the value's
/// end can't be told, so that the marker ends the line. Never the next line.
const List<CredentialPass> hermesCommandCredentials = [
  _headers,
  _options,
  _labels,
  _bearers,
  _urlPasswords,
];

const _marker = '[REDACTED]';

/// Whether the value at [at], in quotes or not, is hidden already.
bool _isMarked(String text, int at) => _marked.matchAsPrefix(text, at) != null;

final _marked = RegExp(r'''["']?\[REDACTED\]''');

/// Whether nothing after the label [match] is its value.
bool _isNone(String text, Match match) =>
    _emptyValue.hasMatch(match[0]!) &&
        !(match[0]!.contains(_spacedEquals) &&
            '"\''.contains(text[match.end])) ||
    _prose.matchAsPrefix(text, match.end) != null;

List<CredentialSpan> _headers(String text) {
  final spans = <CredentialSpan>[];
  final command = CommandText(text);
  for (final match in _header.allMatches(text)) {
    if (spans.isNotEmpty && match.start < spans.last.end) continue;
    final value = match.end;
    if (value == text.length || '\r\n'.contains(text[value])) {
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
    if (_isMarked(text, value) || _isNone(text, match)) continue;
    final keyQuoted = match[2]!.isNotEmpty;
    final name = match[1]!;
    final credential = command.credential(
      match.start,
      value,
      keyQuoted: keyQuoted,
      assigned: match[3] == '=',
      isCookie: name.toLowerCase().contains('cookie'),
    );
    if (credential case (:final start, :final end)) {
      if (start < end &&
          !_isMarked(text, start) &&
          !_reference.hasMatch(text.substring(start, end))) {
        spans.add((start: start, end: end, written: _marker));
      }
      continue;
    }
    // `{"Authorization": token}`: a name, as elsewhere.
    if (keyQuoted) continue;
    spans.add((
      start: match.start,
      end: lineEnd(text, value),
      written: '$name: $_marker',
    ));
  }
  return spans;
}

List<CredentialSpan> _labels(String text) {
  final spans = <CredentialSpan>[];
  final command = CommandText(text);
  for (final match in _label.allMatches(text)) {
    if (spans.isNotEmpty && match.start < spans.last.end) continue;
    final value = match.end;
    if (_isMarked(text, value) || _isNone(text, match)) continue;
    final end = command.valueEnd(value);
    if (end <= value || text.substring(value, end).contains('\n')) continue;
    spans.add((start: match.start, end: end, written: '${match[1]}: $_marker'));
  }
  return spans;
}

List<CredentialSpan> _bearers(String text) => [
  for (final match in _bearer.allMatches(text))
    (start: match.start, end: match.end, written: 'Bearer $_marker'),
];

List<CredentialSpan> _urlPasswords(String text) {
  final spans = <CredentialSpan>[];
  for (final match in _urlPassword.allMatches(text)) {
    if (_isMarked(text, match.start)) continue;
    final runs = match[0]!.indexOf(_mayRun);
    final end = runs < 0 ? match.end : match.start + runs;
    if (end > match.start) {
      spans.add((start: match.start, end: end, written: _marker));
    }
  }
  return spans;
}

List<CredentialSpan> _options(String text) {
  final spans = <CredentialSpan>[];
  for (final words in CommandText(text).commands()) {
    final runs = runsItsWords(words);
    _hideOptions(words, (word, from, {bool assigned = false}) {
      for (final value in word.valueFrom(
        from,
        runs: runs,
        assigned: assigned,
      )) {
        if (_isMarked(text, value.start)) continue;
        spans.add((start: value.start, end: value.end, written: _marker));
      }
    });
  }
  spans.sort((a, b) => a.start.compareTo(b.start));
  var end = 0;
  return [
    for (final span in spans)
      if (span.start >= end)
        (start: span.start, end: end = span.end, written: _marker),
  ];
}

/// Hands [hide] each word of the command [words] that holds a credential, and
/// from where on.
void _hideOptions(
  List<CommandWord> words,
  void Function(CommandWord word, int from, {bool assigned}) hide,
) {
  CommandWord? at(int index) => index < words.length ? words[index] : null;
  void hideFrom(
    CommandWord? word,
    int? Function(String said) from, [
    int skip = 0,
  ]) {
    if (word == null) return;
    final said = word.said;
    // `--header='…'`
    final opens = said.startsWith('"', skip) || said.startsWith("'", skip);
    final at = opens ? skip + 1 : skip;
    final found = from(said.substring(at));
    if (found != null) hide(word, at + found);
  }

  final program = _programOf(words);
  // The word that the program's last option took.
  var taken = -1;
  for (var i = 0; i < words.length; i++) {
    final said = words[i].said;
    final equals = said.indexOf('=');
    if (equals > 0 &&
        equals < 128 &&
        _secretVariable.hasMatch(said.substring(0, equals))) {
      final held = said.substring(equals + 1);
      if (!words[i].canBeCommand && !_number.hasMatch(held)) {
        hide(words[i], equals + 1, assigned: true);
      }
      continue;
    }
    if (_secretFlag.matchAsPrefix(said) case final flag?) {
      if (flag[1] == '=') {
        hide(words[i], flag.end);
      } else if (at(i + 1) case final value? when !value.said.startsWith('-')) {
        // `--secret id=…` names one.
        if (!value.said.startsWith('id=')) hide(value, 0);
        i++;
      }
      continue;
    }
    if (_headerFlag.matchAsPrefix(said) case final flag?) {
      flag[1] == '='
          ? hideFrom(words[i], _headerValue, flag.end)
          : hideFrom(at(i + 1), _headerValue);
      continue;
    }
    if (program == null || i <= program.at || i == taken) continue;
    switch (program.name) {
      case 'curl' when said.startsWith('--'):
        final from = _curlValues[equals < 0 ? said : said.substring(0, equals)];
        if (from == null) continue;
        equals < 0
            ? hideFrom(at(i + 1), from)
            : hideFrom(words[i], from, equals + 1);
      case 'curl' when said.startsWith('-'):
        // Short options in one word, as curl reads them: the first that takes a
        // value has the rest of the word, or the next one.
        var letter = 1;
        while (letter < said.length && _curlSwitches.contains(said[letter])) {
          letter++;
        }
        if (letter == said.length) continue;
        final from = _curlValues['-${said[letter]}'];
        final own = letter + 1 < said.length;
        if (from != null) {
          own
              ? hideFrom(words[i], from, letter + 1)
              : hideFrom(at(i + 1), from);
        }
        if (!own) taken = i + 1;
      case 'http' || 'https' || 'xh' when said == '-a' || said == '--auth':
        hideFrom(at(taken = i + 1), _afterColon);
      case 'http' || 'https' || 'xh' when said.startsWith('--auth='):
        hideFrom(words[i], _afterColon, '--auth='.length);
      case 'gh' || 'wget' when said == '-H':
        hideFrom(at(taken = i + 1), _headerValue);
      case 'sshpass' when said == '-p' && i == program.at + 1:
        hideFrom(at(taken = i + 1), (_) => 0);
      case 'sshpass' when said.startsWith('-p') && i == program.at + 1:
        hide(words[i], 2);
    }
  }
}

/// The program [words] run whose options are known here: the first word, or the
/// one that the first runs (`sudo curl`).
({int at, String name})? _programOf(List<CommandWord> words) {
  var runsAnother = false;
  for (var i = 0; i < words.length; i++) {
    final said = words[i].said;
    final name = said.substring(said.lastIndexOf('/') + 1);
    if (_programs.contains(name)) return (at: i, name: name);
    if (runsAnother || _variable.hasMatch(said)) continue;
    if (!_runners.contains(name)) return null;
    runsAnother = true;
  }
  return null;
}

const _programs = {'curl', 'http', 'https', 'xh', 'gh', 'wget', 'sshpass'};

const _runners = {
  'sudo', 'doas', 'env', 'time', 'nohup', 'exec', 'command', 'timeout', //
  'xargs',
  'nice',
  'watch',
  'then',
  'do',
  'else',
  'if',
  'while',
  'until',
  '!',
  '{',
  'docker', 'podman', 'kubectl', 'nix',
};

/// curl's short options without a value.
const _curlSwitches = '0123469aBfgGiIjJkKlLMnNOpqRsSvVZ#';

/// curl's options that can hold a credential, and where in the value it is.
const _curlValues = <String, int? Function(String value)>{
  '-u': _afterColon,
  '-U': _afterColon,
  '--user': _afterColon,
  '--proxy-user': _afterColon,
  '-b': _cookies,
  '--cookie': _cookies,
  '-H': _headerValue,
};

int? _afterColon(String value) {
  final colon = value.indexOf(':');
  return colon < 0 ? null : colon + 1;
}

/// A name without `=` is the file the cookies are in.
int? _cookies(String value) => value.contains('=') ? 0 : null;

int? _headerValue(String value) => _secretHeader.matchAsPrefix(value)?.end;

/// `Bearer $TOKEN` names a credential and holds none.
final _reference = RegExp(r'^(?:[\w-]+[ \t]+)?\$(?:\w+|\{\w+\})$');

/// A label with its value on the same line, as `credentialAssignment` has them,
/// and with more before it (`db_password=`).
final _label = RegExp(
  r'''(?<![\w.-])([\w.-]{0,60}?(?:api[-_ ]?key|access[-_ ]?token|password|'''
  r'''secret|session[-_ ]?key|[-_]token)\b["']?)[ \t]*[:=][ \t]*'''
  r'''(?:bearer[ \t]+)?(?=\S)(?!(?:null|none|true|false)\b)''',
  caseSensitive: false,
);

/// `password= ls`: the value is empty, and what follows runs. And `password = x`
/// is another language's, where a bare word can be what runs.
final _emptyValue = RegExp(r'''[^ \t]=(?:[ \t]+|\\\n)|[ \t]=[ \t]*$''');

final _spacedEquals = RegExp(r'[ \t]=');

/// `the cookie: is set by the server`
final _prose = RegExp(r'(?:is|was|are|were) ');

/// Where a command of its own can begin.
final _mayRun = RegExp(r'[|;<>()&`]|\$\(');

final _nextLine = RegExp(
  r'(\s*)(?:bearer|basic)[ \t]+[A-Za-z0-9._~+/=-]+',
  caseSensitive: false,
);

/// The headers that hold a credential, anywhere.
final _header = RegExp(
  r'(\b(?:proxy-authorization|authorization|set-cookie|cookie)\b)'
  r'''((?:\\?["'])?)[ \t]*([:=])[ \t]*''',
  caseSensitive: false,
);

/// A header that is named for a credential, where a program is given one.
final _secretHeader = RegExp(
  r'[\w-]*(?:token|secret|key|auth|password|credential|session|signature)'
  r'[\w-]*[ \t]*:[ \t]*',
  caseSensitive: false,
);
final _headerFlag = RegExp(r'--(?:proxy-)?header(=|$)');

final _bearer = RegExp(
  r'\bbearer(?:[ \t]|\\ )+[A-Za-z0-9._~+/=-]+',
  caseSensitive: false,
);

/// The password in `https://name:password@host`, or a key there alone: long and
/// with a number in it, as a name is not.
final _urlPassword = RegExp(
  r'''(?<=(?<![a-z0-9+.-])[a-z][a-z0-9+.-]{0,15}://[^\s/?#'"@:]{0,256}:)'''
  r'''[^\s/?#'"]+(?=@)|'''
  r'''(?<=\bhttps?://)(?=[a-z_-]*\d)[\w-]{16,}(?=@)''',
  caseSensitive: false,
);

final _secretFlag = RegExp(
  '--?(?:password|passwd|passphrase|token|auth-token|access-token|api-key|'
  'apikey|secret|client-secret|secret-key|access-key|oauth2-bearer|bearer)'
  r'(=|$)',
  caseSensitive: false,
);

final _variable = RegExp(r'^\w+=');
final _secretVariable = RegExp(
  r'^[A-Z0-9_]*'
  '(?:TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|ACCESS_KEY|PRIVATE_KEY)'
  r'[A-Z0-9_]*$',
);
final _number = RegExp(r'^\d+$');
