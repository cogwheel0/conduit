import 'dart:math' show max;

import 'package:collection/collection.dart';

final _lineBreak = RegExp(r'[\r\n]');

/// Where the line that [from] is in ends.
int lineEnd(String text, int from) {
  final at = text.indexOf(_lineBreak, from);
  return at < 0 ? text.length : at;
}

typedef _Quoted = ({int open, int close});
typedef CommandSpan = ({int start, int end});

/// One word of a command, as the shell parts them.
final class CommandWord {
  CommandWord._(this._in, this._start, this._end, {required this.known});

  final CommandText _in;
  final int _start;
  final int _end;

  /// Whether its quotes are known ([CommandText._lost]).
  final bool known;

  late final _Quoted? _quotes = known ? _in._quotesOf(_start, _end) : null;
  late final int _from = _quotes == null ? _start : _start + 1;

  /// What it says, without the quotes it stands in.
  late final String said = _in._text.substring(
    _from,
    _quotes == null ? _end : _end - 1,
  );

  /// Whether it stands in quotes and can be a command itself (`sh -c '…'`),
  /// which is read as one.
  bool get canBeCommand => _quotes != null && said.contains(CommandText._parts);

  /// What it says from [at] on, in the whole text, if that is a value to hide:
  /// not empty, no reference (`$TOKEN` names a credential and holds none), and
  /// nothing that runs in its place. Where its program [runs] what it is given, it
  /// ends where that could begin a command, whatever quotes it stands in: in
  /// several parts where quotes are in it, which stay, or what follows would be
  /// read by others.
  List<CommandSpan> valueFrom(
    int at, {
    bool runs = false,
    bool assigned = false,
  }) {
    var start = _from + at;
    var end = _from + said.length;
    var quotes = _quotes;
    if (quotes == null && known && start < end) {
      // `--token='…'` and `--user='name:…'`
      quotes = _in._around(start);
      if (quotes != null && quotes.close == end - 1) {
        if (quotes.open == start) start++;
        end--;
      } else {
        quotes = null;
      }
    }
    if (runs) {
      final cut = _in._beforePart(start, end, assigned: assigned);
      if (cut < end && known && quotes == null) {
        return [
          for (final (:part, :literal) in _in._betweenQuotes(start, cut))
            ?_hidden(part, literal: literal),
        ];
      }
      end = cut;
    }
    final literal = quotes != null && _in._text[quotes.open] == "'";
    return [?_hidden((start: start, end: end), literal: literal)];
  }

  CommandSpan? _hidden(CommandSpan part, {required bool literal}) {
    final (:start, :end) = part;
    if (start >= end) return null;
    final value = _in._text.substring(start, end);
    if (!literal && (value.contains(r'$') || value.contains('`'))) return null;
    // The end of a line that does not go on. No value goes over one.
    if (value.contains('\n') || _onlyEscape.hasMatch(value)) return null;
    return (start: _in._inAll(start), end: _in._inAll(end));
  }
}

final _onlyEscape = RegExp(r'^[\\\r]+$');

/// Whether the program of [words] runs what it is given (`bash -c`, `ssh host`),
/// or can hand it to one that does (`docker exec web sh -c`, `echo … | sh`). Not
/// certain: it does, so that what runs is shown.
///
/// Nor is it certain where the text around it says what a name means, or has a
/// shell read what a variable holds.
bool runsItsWords(List<CommandWord> words) {
  final (:program, :known) = _programOf(words);
  final whole = words.firstOrNull?._in._all;
  if (!known || (whole?._saysWhatRuns ?? false)) return true;
  if (program != null && _runNothing.contains(_nameOf(program))) return false;
  if (whole?._hasShellForNames ?? false) return true;
  final isRead =
      words.isNotEmpty &&
      (words.first._in._canReadWhatIsSaid ||
          words.any((word) => word.said.startsWith('-v')));
  return words.any((word) {
    final name = _nameOf(word);
    return (_shells.contains(name) || isRead && _say.contains(name)) &&
        _path.hasMatch(word.said);
  });
}

/// The program that [words] come to, behind what only passes it on, if there is
/// one, and whether that is [known]: an option that isn't here can take the next
/// word, or run a shell (`sudo -s`).
({CommandWord? program, bool known}) _programOf(List<CommandWord> words) {
  const unknown = (program: null, known: false);
  var i = 0;
  while (i < words.length) {
    final word = words[i++];
    if (_assigns.hasMatch(word.said)) continue;
    final options = _passOn[_nameOf(word)];
    if (options == null) return (program: word, known: true);
    for (; i < words.length && words[i].said.startsWith('-'); i++) {
      final said = words[i].said;
      if (said == '--') {
        i++;
        break;
      }
      final taken = options.read(said);
      if (taken == null) return unknown;
      if (taken && (++i >= words.length || !_plain.hasMatch(words[i].said))) {
        return unknown;
      }
    }
    if (options.time &&
        (i >= words.length || !_time.hasMatch(words[i++].said))) {
      return unknown;
    }
  }
  return (program: null, known: true);
}

String _nameOf(CommandWord word) =>
    word.said.substring(word.said.lastIndexOf('/') + 1);

/// A program by its name or its place, as an address is not.
final _path = RegExp(r'^[\w./~+-]+$');
final _assigns = RegExp(r'^\w+=');

/// A word that stays one word, whatever the shell makes of it.
final _plain = RegExp(r'^(?:[\w./~+:@%,=-]+|\{\})$');
final _time = RegExp(r'^\d+(?:\.\d+)?[smhd]?$');

/// The options of a program that passes on another one: those alone, those with a
/// value, both by their letters, and the same by their names. With [time] a time
/// stands before the program.
final class _Options {
  const _Options({
    this.alone = '',
    this.valued = '',
    this.names = const {},
    this.valuedNames = const {},
    this.time = false,
  });

  final String alone;
  final String valued;
  final Set<String> names;
  final Set<String> valuedNames;
  final bool time;

  /// Whether [said] takes the next word. Null where it isn't known.
  bool? read(String said) {
    if (said.startsWith('--')) {
      final equals = said.indexOf('=');
      final name = said.substring(2, equals < 0 ? said.length : equals);
      if (valuedNames.contains(name)) {
        return equals < 0 ? true : (_plain.hasMatch(said) ? false : null);
      }
      return equals < 0 && names.contains(name) ? false : null;
    }
    for (var at = 1; at < said.length; at++) {
      if (alone.contains(said[at])) continue;
      if (!valued.contains(said[at]) || !_plain.hasMatch(said)) {
        return said.endsWith('{}') && valued.contains(said[at]) ? false : null;
      }
      return at == said.length - 1;
    }
    return said.length == 1 ? null : false;
  }
}

/// What only passes on the program after it.
final _passOn = {
  'sudo': const _Options(
    alone: 'nEHSkAPb',
    valued: 'ugp',
    names: {'non-interactive', 'preserve-env', 'set-home', 'stdin'},
    valuedNames: {'user', 'group', 'prompt'},
  ),
  'doas': const _Options(alone: 'n', valued: 'u'),
  'env': const _Options(
    alone: 'i0',
    valued: 'uC',
    names: {'ignore-environment', 'null'},
    valuedNames: {'unset', 'chdir'},
  ),
  'timeout': const _Options(
    alone: 'v',
    valued: 'ks',
    names: {'preserve-status', 'foreground', 'verbose'},
    valuedNames: {'kill-after', 'signal'},
    time: true,
  ),
  'xargs': const _Options(alone: '0rt', valued: 'InPLdas'),
  'nice': const _Options(valued: 'n', valuedNames: {'adjustment'}),
  'time': const _Options(alone: 'p'),
  for (final name in [
    'nohup', 'exec', 'command', 'then', 'do', 'else', 'if', 'while', //
    'until', '!', '{',
  ])
    name: const _Options(),
};

/// Programs whose words are theirs alone.
const _runNothing = {'curl', 'wget', 'http', 'https', 'xh'};

const _shells = {
  'sh', 'bash', 'dash', 'zsh', 'ksh', 'fish', 'eval', 'ssh', 'su', 'watch', //
  'parallel', 'tmux', 'screen', 'trap', 'script', 'flock', 'sg', 'runuser', //
  'csh', 'tcsh', 'ash', 'mksh', 'busybox', 'pwsh',
};

/// What writes its words, where a shell can read them
/// ([CommandText._canReadWhatIsSaid]), or keeps them for one (`printf -v`).
const _say = {'echo', 'printf'};

/// A command's text by the shell's quotes and words, as far as they can be told
/// ([_lost]).
final class CommandText {
  CommandText(String text) : this._(text, null, 0, null);

  CommandText._(this._text, this._at, this._depth, this._outer) {
    _read();
  }

  /// A command in a command in a command is read no deeper.
  static const _deepest = 3;

  final String _text;

  /// Where each of its characters is in the text around it all; null at the top.
  final List<int>? _at;
  final int _depth;

  /// The text it is a part of; null at the top.
  final CommandText? _outer;
  final List<_Quoted> _quoted = [];
  final List<CommandSpan> _comments = [];
  final Map<int, CommandText> _inner = {};

  /// From here on what is quoted is not known.
  late int _lost = _text.length;

  CommandText get _all => _outer?._all ?? this;

  /// Whether it gives a name a meaning of its own, or runs what it puts together:
  /// then any of its commands can run what it is given.
  late final bool _saysWhatRuns =
      _meaning.hasMatch(_text) ||
      _commandsTo(_lost).any((words) {
        final program = _programOf(words).program;
        return program != null && _putTogether.hasMatch(program.said);
      });

  static final _meaning = RegExp(
    r'\b(?:function|alias|hash|eval)\b|\([ \t]*\)|\$(?:_\b|\{_\})',
  );
  static final _putTogether = RegExp(r'''[\\"'$`*?]''');

  /// Whether a shell in it, or what runs a file or a text, can read what its
  /// variables hold.
  late final bool _hasShellForNames =
      _text.contains(r'$') && (_hasShell || _runsText.hasMatch(_text));

  static final _runsText = RegExp(
    r'(?:^|[\s;|&(!{])(?:\.|source|chmod)[ \t]|'
    r'\b(?:python[\d.]*|perl|ruby|node|php)[ \t]+-\w*[cer]\b',
  );

  /// Whether what a command of the whole text says can go anywhere but on the
  /// screen: into another one, a file or a variable.
  late final bool _canReadWhatIsSaid =
      _outer?._canReadWhatIsSaid ?? _goesOn.hasMatch(_text);

  static final _goesOn = RegExp(
    r'[>`(]|(?<!\|)\|(?!\|)|\bprintf(?:[ \t]|\\\n)+-v',
  );

  int _inAll(int here) => _at == null ? here : _at[here];

  void _read() {
    final text = _text;
    // For each open bracket, whether its word goes on after it (`$(…)`).
    final brackets = <bool>[];
    var goesOn = false;
    var at = 0;
    while (at < text.length) {
      switch (text[at]) {
        case r'\':
          at += 2;
        case '(':
          brackets.add(at > 0 && r'$<>'.contains(text[at - 1]));
          at++;
        case ')':
          goesOn = brackets.isNotEmpty && brackets.removeLast();
          at++;
        case '#'
            when at == 0 ||
                _beforeWord.contains(text[at - 1]) &&
                    !(goesOn && text[at - 1] == ')'):
          final end = text.indexOf('\n', at);
          _comments.add((start: at, end: end < 0 ? text.length : end));
          at = _comments.last.end;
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

  static const _beforeWord = ' \t\n;|&()<>';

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
    final index = _quoted.lowerBoundBy<num>((
      open: at,
      close: at,
    ), (it) => it.close);
    if (index == _quoted.length) return null;
    final it = _quoted[index];
    return it.open <= at ? it : null;
  }

  CommandSpan? _commentAt(int at) {
    final index = _comments.lowerBoundBy<num>((
      start: at + 1,
      end: at + 1,
    ), (it) => it.end);
    if (index == _comments.length) return null;
    final it = _comments[index];
    return it.start <= at ? it : null;
  }

  /// The quotes that [start] to [end] stands in as a whole.
  _Quoted? _quotesOf(int start, int end) {
    final it = start < end && start < _lost ? _around(start) : null;
    return it != null && it.open == start && it.close == end - 1 ? it : null;
  }

  /// What stands in [quoted], as the command it is given to reads it.
  CommandText _within(_Quoted quoted) => _inner[quoted.open] ??= () {
    final escapes = _text[quoted.open] == '"';
    final text = StringBuffer();
    final from = <int>[];
    for (var at = quoted.open + 1; at < quoted.close; at++) {
      from.add(_inAll(at));
      if (escapes && _text[at] == r'\' && r'\"$`'.contains(_text[at + 1])) at++;
      text.write(_text[at]);
    }
    from.add(_inAll(quoted.close));
    return CommandText._(text.toString(), from, _depth + 1, this);
  }();

  /// What a comment says, as if it were a command: nothing of it runs.
  CommandText _said(CommandSpan comment) =>
      _inner[comment.start] ??= CommandText._(
        _text.substring(comment.start + 1, comment.end),
        [for (var at = comment.start + 1; at <= comment.end; at++) _inAll(at)],
        _depth + 1,
        this,
      );

  /// The commands it holds by their words, those in quotes and in comments, too.
  Iterable<List<CommandWord>> commands() sync* {
    yield* _commandsTo(_lost);
    yield* _looseCommands();
    if (_depth == _deepest) return;
    for (final quoted in _quoted) {
      if (_text.substring(quoted.open, quoted.close).contains(_parts)) {
        yield* _within(quoted).commands();
      }
    }
    for (final comment in _comments) {
      yield* _said(comment).commands();
    }
  }

  static final _parts = RegExp(r'[ \t\n;|&()<>`]|\$\(');
  static final _begins = RegExp(r'[\n;|&()<>`]|\$\(');
  static const _apart = ' \t\n;|&()<>';

  Iterable<List<CommandWord>> _commandsTo(int limit) sync* {
    var words = <CommandWord>[];
    var at = 0;
    while (at < limit) {
      final char = _text[at];
      if (char == ' ' || char == '\t' || _text.startsWith('\\\n', at)) {
        at += char == r'\' ? 2 : 1;
      } else if (char == '<' || char == '>') {
        // Where it reads and writes is no word of the command: `2>&1`, `> file`.
        if (words.isNotEmpty &&
            words.last._end == at &&
            _descriptor.hasMatch(words.last.said)) {
          words.removeLast();
        }
        // What it reads from there is given to it: `bash <<< …`.
        final isGiven = _text.startsWith('<<<', at);
        at = _redirect.matchAsPrefix(_text, at)!.end;
        if (!isGiven && at < limit && !_apart.contains(_text[at])) {
          at = _wordEnd(at) ?? limit;
        }
      } else if (_commentAt(at) case final comment? when comment.start == at) {
        at = comment.end;
      } else if (_apart.contains(char)) {
        if (words.isNotEmpty) yield words;
        words = [];
        at++;
      } else {
        final start = at;
        at = _wordEnd(at) ?? limit;
        if (at > limit) at = limit;
        words.add(CommandWord._(this, start, at, known: true));
      }
    }
    if (words.isNotEmpty) yield words;
  }

  static final _descriptor = RegExp(r'^\d+$');
  static final _redirect = RegExp(r'[<>&|]+(?:[ \t]|\\\n)*');

  /// Where quotes are not known: words of plain characters, apart at whatever
  /// could be a quote or begin a command.
  Iterable<List<CommandWord>> _looseCommands() sync* {
    if (_lost >= _text.length) return;
    var words = <CommandWord>[];
    for (final part in _loose.allMatches(_text, _lost)) {
      if (part[1] != null) {
        words.add(CommandWord._(this, part.start, part.end, known: false));
      } else if (words.isNotEmpty) {
        yield words;
        words = [];
      }
    }
    if (words.isNotEmpty) yield words;
  }

  static final _loose = RegExp(
    r'''([^\s;|&()<>"'`\\$]+)|[^ \t;|&()<>"'`\\$]?[\n\r;|&()<>"'`\\$]''',
  );

  /// Where the word at [from], outside quotes, ends. Null where its quotes can't
  /// be told.
  int? _wordEnd(int from) {
    var at = from;
    while (at < _text.length) {
      if (at >= _lost) return null;
      final char = _text[at];
      if (char == r'\') {
        at += 2;
      } else if (char == '"' || char == "'") {
        final quoted = _around(at);
        if (quoted == null || quoted.open != at) return null;
        at = quoted.close + 1;
      } else if (_apart.contains(char)) {
        return at;
      } else {
        at++;
      }
    }
    return _text.length;
  }

  /// The parts of [start] to [end] in one word, which begins outside quotes,
  /// between its quotes, and whether nothing in them is read (`'…'`).
  Iterable<({CommandSpan part, bool literal})> _betweenQuotes(
    int start,
    int end,
  ) sync* {
    String? quote;
    var from = start;
    for (var at = start; at < end; at++) {
      final char = _text[at];
      if (char == r'\' && quote != "'") {
        at++;
      } else if (quote == null ? '"\''.contains(char) : char == quote) {
        yield (part: (start: from, end: at), literal: quote == "'");
        quote = quote == null ? char : null;
        from = at + 1;
      }
    }
    yield (part: (start: from, end: end), literal: quote == "'");
  }

  /// Where the value at [value], after its label, ends: [value] itself where
  /// there is none to hide.
  int valueEnd(int value) => _valueEnd(value, value);

  /// [end], or the first place before it from [start] where a command could begin.
  /// After an [assigned] value it does at a space, too: `password=x ls`.
  int _beforePart(int start, int end, {required bool assigned}) {
    final at = _text.substring(start, end).indexOf(assigned ? _parts : _begins);
    return at < 0 ? end : start + at;
  }

  /// The commands here whose program runs what it is given, by where they stand.
  late final List<CommandSpan> _running = [
    for (final words in _commandsTo(_lost))
      if (runsItsWords(words))
        (start: words.first._start, end: words.last._end),
  ];

  bool _isRun(int at) {
    final index = _running.lowerBoundBy<num>((
      start: at + 1,
      end: at + 1,
    ), (it) => it.end);
    return index < _running.length && _running[index].start <= at;
  }

  int _valueEnd(int all, int here) {
    if (here < _lost && _depth < _deepest) {
      if (_commentAt(here) case final comment? when here > comment.start) {
        return _said(comment)._valueEnd(all, here - comment.start - 1);
      }
      final around = _around(here);
      // A quote that closes here: the value is empty.
      if (around?.close == here) return all;
      if (around != null && around.open < here) {
        final inner = _within(around);
        final at = _indexIn(inner._at!, all);
        return at < 0 ? all : inner._valueEnd(all, at);
      }
      if (_isRun(here)) {
        final from = around == null ? here : here + 1;
        final word = _wordEnd(here) ?? _text.length;
        final end = _beforePart(
          from,
          _runsAt(word) ? word - 1 : word,
          assigned: true,
        );
        return end == from ? all : _inAll(end);
      }
      // `"password": "…",`
      if (around != null && _closes(around.close)) {
        return _inAll(around.close + 1);
      }
      if (_wordEnd(here) case final wordEnd?) {
        // `$(` runs in place of a value. In another language a name is called or
        // looked up in.
        if (_runsAt(wordEnd)) return _inAll(wordEnd - 1);
        final called = wordEnd < _text.length && _text[wordEnd] == '(';
        return called || _text.substring(here, wordEnd).contains('[')
            ? all
            : _inAll(wordEnd);
      }
    }
    // Plain characters only, in quotes or not. Where a shell can read them, they
    // end with the first word: the next one can run.
    final plain = _plainValue.matchAsPrefix(_text, here);
    if (plain == null) return all;
    final word = _canReadWhatIsSaid && _hasShell || _all._saysWhatRuns
        ? _text.substring(here, plain.end).indexOf(_space)
        : -1;
    return _inAll(word < 0 ? plain.end : here + word);
  }

  late final bool _hasShell = _namesShell.hasMatch(_text);
  static final _space = RegExp(r'[ \t]');
  static final _namesShell = RegExp('\\b(?:${_shells.join('|')})\\b');

  static final _plainValue = RegExp(
    r'''"[^"\\;|&()<>`$\r\n]+"|'[^'\\;|&()<>`$\r\n]+'|[^\s,"'\\;|&()<>`$]+''',
  );

  /// The credential after the header named at [label], whose value starts at
  /// [value]. Null where its end can't be told.
  CommandSpan? credential(
    int label,
    int value, {
    required bool keyQuoted,
    required bool assigned,
    required bool isCookie,
  }) {
    final found = _credential(
      label,
      value,
      keyQuoted: keyQuoted,
      assigned: assigned,
      isCookie: isCookie,
    );
    return found == null
        ? null
        : (start: _inAll(found.start), end: _inAll(found.end));
  }

  CommandSpan? _credential(
    int label,
    int value, {
    required bool keyQuoted,
    required bool assigned,
    required bool isCookie,
  }) {
    if (value > _lost) return null;
    CommandSpan? inner(CommandText text) {
      final from = _indexIn(text._at!, _inAll(label));
      final at = _indexIn(text._at, _inAll(value));
      if (from < 0 || at < 0) return null;
      final found = text._credential(
        from,
        at,
        keyQuoted: keyQuoted,
        assigned: assigned,
        isCookie: isCookie,
      );
      if (found == null) return null;
      return (
        start: _here(text._at[found.start]),
        end: _here(text._at[found.end]),
      );
    }

    if (_commentAt(label) case final comment?) {
      return _depth == _deepest ? null : inner(_said(comment));
    }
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
      // What a shell is given to run is no header.
      if (_runsNext.hasMatch(
        _text.substring(max(0, around.open - 24), around.open),
      )) {
        return null;
      }
      if (!keyQuoted) return _whole(value, around.close);
      final own = _around(value);
      return own == null || own.open != value
          ? null
          : _whole(value + 1, own.close);
    }
    if (_depth == _deepest) return null;
    // A command in quotes (`bash -c "…"`): by its own.
    final found = inner(_within(around));
    if (found == null) return null;
    // One that ends as the command does ends there only if its quote does.
    return _text.substring(found.end, around.close).trim().isEmpty &&
            !_closes(around.close)
        ? null
        : found;
  }

  static final _runsNext = RegExp(r'(?:\s-[A-Za-z]*c|\beval)\s+$');

  /// [_inAll] the other way.
  int _here(int inAll) => _at == null ? inAll : lowerBound(_at, inAll);

  /// [start] up to the closing quote at [close], if the quote is what it looks
  /// like: the word ends with it, and it is one line.
  CommandSpan? _whole(int start, int close) {
    if (start > close) return null;
    final said = _text.substring(start, close);
    final line = _text[close] == '"' ? said.replaceAll('\\\n', '') : said;
    return !line.contains(_lineBreak) && _closes(close)
        ? (start: start, end: close)
        : null;
  }

  /// Whether the word ends with the quote at [close].
  bool _closes(int close) =>
      close + 1 >= _text.length || _afterQuote.contains(_text[close + 1]);

  static const _afterQuote = ' \t\r\n;|&()<>,]}';

  CommandSpan? _unquoted(int value, {required bool assigned}) {
    final first = _credentialEnd(value);
    if (first == null) return null;
    final word = _text.substring(value, first);
    final spaced = value > 0 && ' \t'.contains(_text[value - 1]);
    // The next word of the same command, if it has one.
    CommandSpan? next(int from) {
      final at = _gaps.matchAsPrefix(_text, from)!.end;
      final end = at == from ? null : _credentialEnd(at);
      return end == null || end == at ? null : (start: at, end: end);
    }

    bool endsAt(int from) {
      final at = _gaps.matchAsPrefix(_text, from)!.end;
      return at >= _text.length || '\r\n;|&)'.contains(_text[at]);
    }

    if (_singleScheme.hasMatch(word)) {
      final credential = next(first);
      return credential == null && !endsAt(first)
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
    if (word.startsWith('"') || word.startsWith("'") || endsAt(first)) {
      return (start: value, end: first);
    }
    // More follows it: a scheme, or half a masked value, is not all of it.
    return (assigned || !spaced) &&
            !_mayBeScheme.hasMatch(word) &&
            !word.startsWith('***')
        ? (start: value, end: first)
        : null;
  }

  /// [_wordEnd], or null where the word runs a command.
  int? _credentialEnd(int from) {
    final end = _wordEnd(from);
    return end == null || _runsAt(end) ? null : end;
  }

  bool _runsAt(int at) => at > 0 && _text.startsWith(r'$(', at - 1);

  static final _gaps = RegExp(r'(?:[ \t]|\\\n)*');

  /// Schemes followed by one credential without a space in it.
  static final _singleScheme = RegExp(
    r'^(?:bearer|basic|token|negotiate|ntlm|apikey|api-key)$',
    caseSensitive: false,
  );
  static final _mayBeScheme = RegExp(r'^[A-Za-z][A-Za-z0-9-]{0,23}$');
  static final _startsWithScheme = RegExp(
    r'^(?:bearer|basic|token)(?:\\ |$)',
    caseSensitive: false,
  );
}

/// Where [value] is in [sorted], or -1.
int _indexIn(List<int> sorted, int value) {
  final at = lowerBound(sorted, value);
  return at < sorted.length && sorted[at] == value ? at : -1;
}
