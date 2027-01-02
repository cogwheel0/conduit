import 'dart:math' show max;

import 'package:markdown/markdown.dart' as md;

import 'linear_inline_syntaxes.dart' show conduitGitHubWebExtensionSet;
import 'reference_links.dart' show referenceName;
import 'spoken_definitions.dart' show blockPosition;

/// A link's address or a footnote, as the text that defines it has it.
typedef StepDefinition = ({String name, bool footnote, String source});

/// The steps of one answer, each to be drawn as a text of its own, and what one
/// of them needs from another: the address of a link, or a footnote.
///
/// Each link leads where it does in the whole answer: the first definition of
/// its name counts, also for the steps above it. A footnote is its step's own
/// where that has one, for each step may count its own from one.
final class StepDefinitions {
  final List<_Step> _steps = [];

  /// The definitions that each of [steps] uses and another one has, to stand
  /// before its text, where they draw nothing. Empty for one that needs none.
  /// The last may still be [growing]: a definition at its very end isn't all
  /// there.
  ///
  /// Only a step that changed since the last call is read again.
  List<String> bring(List<String> steps, {bool growing = false}) {
    var changed = _steps.length != steps.length;
    if (_steps.length > steps.length) _steps.length = steps.length;
    for (final (index, text) in steps.indexed) {
      final grows = growing && index == steps.length - 1;
      final before = index < _steps.length ? _steps[index] : null;
      if (before != null && before.grows == grows && before.text == text) {
        continue;
      }
      final step = _Step(text, grows);
      if (before == null) {
        _steps.add(step);
      } else {
        _steps[index] = step;
        _room += before.taken;
        changed |= !_same(before.defines, step.defines);
      }
    }
    if (_steps.length < 2 || _steps.every((step) => step.defines.isEmpty)) {
      return List.filled(steps.length, '');
    }
    if (changed) _readFirsts(steps);
    return [
      for (final (index, step) in _steps.indexed)
        step.brought ??= _broughtTo(index, step),
    ];
  }

  final Map<String, (int, String)> _links = {};
  final Map<String, (int, String)> _footnotes = {};
  var _room = 0;

  void _readFirsts(List<String> steps) {
    _links.clear();
    _footnotes.clear();
    _room = max(
      _leastRoom,
      steps.fold(0, (length, step) => length + step.length),
    );
    for (final (index, step) in _steps.indexed) {
      step
        ..brought = null
        ..taken = 0;
      for (final (:name, :footnote, :source) in step.defines) {
        (footnote ? _footnotes : _links).putIfAbsent(
          name,
          () => (index, source),
        );
      }
    }
  }

  String _broughtTo(int index, _Step step) {
    final own = {for (final it in step.defines) '${it.footnote} ${it.name}'};
    // The links before the footnotes: one of these can have a definition in it,
    // and the first that is read counts.
    final links = StringBuffer();
    final footnotes = StringBuffer();
    final brought = <String>[];
    final seen = <String>{};
    // One long definition named in every step would make an answer many times its
    // size.
    bool take(StringBuffer into, String source) {
      if (source.length > _room) return false;
      _room -= source.length;
      step.taken += source.length;
      into.write('$source\n\n');
      return true;
    }

    void look(String text, {required bool isBrought}) {
      for (final match in _labels.allMatches(text)) {
        final written = match[1];
        if (written == null) continue;
        final footnote = written.startsWith('^');
        final name = footnote
            ? written.substring(1).toLowerCase()
            : referenceName(written);
        final key = '$footnote $name';
        if (seen.contains(key) || footnote && own.contains(key)) continue;
        final found = (footnote ? _footnotes : _links)[name];
        if (found == null || found.$1 == index && !isBrought) continue;
        if (footnote) {
          if (!take(footnotes, found.$2)) continue;
          brought.add(found.$2);
        } else if (!take(links, found.$2)) {
          // Left out, it must not give way to a later one of its name.
          if (!isBrought && !own.contains(key)) continue;
          links.write('[$written]: about:blank\n\n');
        }
        seen.add(key);
      }
    }

    look(step.text, isBrought: false);
    while (brought.isNotEmpty) {
      look(brought.removeLast(), isBrought: true);
    }
    return '$links$footnotes';
  }

  /// As much as `package:markdown` allows the links of any text.
  static const _leastRoom = 100000;

  static bool _same(List<StepDefinition> a, List<StepDefinition> b) =>
      a.length == b.length && a.indexed.every((it) => it.$2 == b[it.$1]);
}

final class _Step {
  _Step(this.text, this.grows) : defines = definitionsIn(text, growing: grows);

  final String text;
  final bool grows;
  final List<StepDefinition> defines;

  /// What it gets, and how much of the room for definitions that took.
  String? brought;
  int taken = 0;
}

/// What may name a definition, and what is escaped, which begins no name. One
/// more than does is no matter: a definition that nothing names draws nothing.
/// Markdown allows a name this length.
final _labels = RegExp(r'\\.|\[((?:[^\[\]\\]|\\.){1,999})\]', dotAll: true);

/// The definitions that Markdown reads in [text], in its order, without the
/// marks of a list or a quote they stand in. Still [growing], one that its end
/// may be part of is left out: an address up to its line's end, and a footnote
/// until something else follows it, as it can have many lines.
List<StepDefinition> definitionsIn(String text, {bool growing = false}) {
  if (!text.contains(']:')) return const [];
  if (!growing) return _read(text);
  final lines = text.substring(0, text.lastIndexOf('\n') + 1);
  return [
    ..._read(lines).where((it) => !it.footnote),
    if (text.contains('[^'))
      ..._read(text, growing: true).where((it) => it.footnote),
  ];
}

List<StepDefinition> _read(String text, {bool growing = false}) {
  final found = <StepDefinition>[];
  final document = md.Document(
    withDefaultBlockSyntaxes: false,
    extensionSet: md.ExtensionSet([
      for (final syntax in conduitGitHubWebExtensionSet.blockSyntaxes)
        syntax is md.FootnoteDefSyntax
            ? _Footnotes(found, growing: growing)
            : syntax,
      const md.EmptyBlockSyntax(),
      const md.HtmlBlockSyntax(),
      const md.SetextHeaderSyntax(),
      const md.HeaderSyntax(),
      const md.CodeBlockSyntax(),
      const md.BlockquoteSyntax(),
      const md.HorizontalRuleSyntax(),
      const md.UnorderedListSyntax(),
      const md.OrderedListSyntax(),
      _Links(found),
      const md.ParagraphSyntax(),
    ], const []),
  );
  try {
    md.BlockParser([
      for (final line in text.split('\n')) md.Line(line.replaceFirst('\r', '')),
    ], document).parseLines();
  } catch (_) {
    // It fails on some broken texts: what it found by then counts.
  }
  return found;
}

String _sourceOf(md.BlockParser parser, int from) => [
  for (final line in parser.lines.getRange(from, blockPosition(parser)))
    line.content,
].join('\n').trimRight();

class _Links extends md.LinkReferenceDefinitionSyntax {
  const _Links(this.found);

  final List<StepDefinition> found;

  @override
  md.Node? parse(md.BlockParser parser) {
    final from = blockPosition(parser);
    final node = super.parse(parser);
    final source = _sourceOf(parser, from);
    final label = _labels.firstMatch(source)?[1];
    if (label != null) {
      found.add((name: referenceName(label), footnote: false, source: source));
    }
    return node;
  }
}

class _Footnotes extends md.FootnoteDefSyntax {
  const _Footnotes(this.found, {required this.growing});

  final List<StepDefinition> found;
  final bool growing;

  @override
  md.Node? parse(md.BlockParser parser) {
    final from = blockPosition(parser);
    final name = pattern.firstMatch(parser.current.content)![2]!.toLowerCase();
    final node = super.parse(parser);
    if (!growing || !parser.isDone) {
      found.add((name: name, footnote: true, source: _sourceOf(parser, from)));
    }
    return node;
  }
}
