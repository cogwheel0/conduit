import 'package:conduit_core/models/interface_settings.dart'
    show ChatTextDirection;
import 'package:conduit_core/utils/reading_direction.dart';
import 'package:flutter/widgets.dart';

import '../compiled_markdown_document.dart';

/// Which way the messages under it read. Without one, and with
/// [ChatTextDirection.auto], each paragraph reads as its own text does.
class ReadingDirectionScope extends InheritedWidget {
  const ReadingDirectionScope({
    super.key,
    required this.direction,
    required super.child,
  });

  final ChatTextDirection direction;

  static ChatTextDirection of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ReadingDirectionScope>()
          ?.direction ??
      ChatTextDirection.auto;

  /// The one direction the messages have by the setting, if it names one.
  static TextDirection? settledOf(BuildContext context) =>
      switch (of(context)) {
        ChatTextDirection.auto => null,
        ChatTextDirection.leftToRight => TextDirection.ltr,
        ChatTextDirection.rightToLeft => TextDirection.rtl,
      };

  /// The direction of [text] by the setting, else by its first letter.
  static TextDirection textDirectionOf(BuildContext context, String text) =>
      settledOf(context) ??
      switch (readsRightToLeft(text)) {
        null => Directionality.of(context),
        true => TextDirection.rtl,
        false => TextDirection.ltr,
      };

  @override
  bool updateShouldNotify(ReadingDirectionScope old) =>
      old.direction != direction;
}

/// A whole message or note in the direction the setting names, if it does.
/// It is always wrapped, so that what is open in it stays when that changes.
class DirectedDocument extends StatelessWidget {
  const DirectedDocument({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection:
        ReadingDirectionScope.settledOf(context) ?? Directionality.of(context),
    child: child,
  );
}

/// A block of a message in the direction its own text has, unless the setting
/// names one for all. It starts at that side of the page; [inCell], a table's
/// cell, where the others of its column do. [holdsBlocks] keeps what is open in
/// it when the direction changes: what stands around it is always the same.
class DirectedBlock extends StatelessWidget {
  const DirectedBlock({
    super.key,
    required this.rightToLeft,
    this.inCell = false,
    this.holdsBlocks = false,
    required this.child,
  });

  /// Null when the text doesn't say: it reads as what is around it.
  final bool? rightToLeft;
  final bool inCell;
  final bool holdsBlocks;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final around = Directionality.of(context);
    final own = ReadingDirectionScope.of(context) != ChatTextDirection.auto
        ? around
        : switch (rightToLeft) {
            null => around,
            true => TextDirection.rtl,
            false => TextDirection.ltr,
          };
    if (own == around && !holdsBlocks) return child;
    return Directionality(
      textDirection: own,
      child: inCell
          // The end of its own direction is the start of the table's.
          ? DefaultTextStyle.merge(textAlign: TextAlign.end, child: child)
          : Align(
              alignment: AlignmentDirectional.topStart,
              // As wide as what it holds, unless it goes to the other side.
              widthFactor: own == around ? 1 : null,
              heightFactor: 1,
              child: child,
            ),
    );
  }
}

/// Code, which reads left to right in every language.
class LeftToRight extends StatelessWidget {
  const LeftToRight({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Directionality(textDirection: TextDirection.ltr, child: child);
}

/// [readsRightToLeft] for the text of [nodes], which code and formulas are no
/// part of. It looks no further than the first letter.
bool? nodesReadRightToLeft(Iterable<CompiledMarkdownNode> nodes) {
  for (final node in nodes) {
    final reads = switch (node) {
      CompiledMarkdownText(:final text, :final containsLatexPlaceholders) =>
        readsRightToLeft(
          containsLatexPlaceholders ? text.replaceAll(_formula, '') : text,
        ),
      CompiledMarkdownElement(tag: 'code' || 'pre') => null,
      CompiledMarkdownElement(:final children) => nodesReadRightToLeft(
        children,
      ),
      _ => null,
    };
    if (reads != null) return reads;
  }
  return null;
}

/// The first words of [markdown] without its code, which its direction
/// doesn't go by.
String wordsAtTheStartOf(String markdown) =>
    (markdown.length > 2000 ? markdown.substring(0, 2000) : markdown)
        .replaceAll(_code, '');

final _code = RegExp(r'(`{3,})[^]*?(?:\1|$)|(`+)[^`][^]*?\2');

final _formula = RegExp(r'LATEX_(?:BLOCK|INLINE)_\d+');

/// A text field whose lines begin where the text in [controller] says.
class TypedTextDirection extends StatelessWidget {
  const TypedTextDirection({
    super.key,
    required this.controller,
    required this.child,
  });

  final TextEditingController controller;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller,
    builder: (context, value, child) => Directionality(
      textDirection: ReadingDirectionScope.textDirectionOf(context, value.text),
      child: child!,
    ),
    child: child,
  );
}

/// A message without markdown, each of its paragraphs in its own direction.
class DirectedPlainText extends StatelessWidget {
  const DirectedPlainText(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final parts = _parts(context);
    if (parts.length == 1) return _text(parts.single);
    // As wide as the widest: the others keep to their own side.
    return IntrinsicWidth(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final part in parts)
            _text(
              part,
              first: identical(part, parts.first),
              last: identical(part, parts.last),
            ),
        ],
      ),
    );
  }

  Text _text(
    (TextDirection, String) part, {
    bool first = true,
    bool last = true,
  }) => Text(
    part.$2,
    style: style,
    softWrap: true,
    textAlign: TextAlign.start,
    textDirection: part.$1,
    textWidthBasis: TextWidthBasis.longestLine,
    textHeightBehavior: TextHeightBehavior(
      applyHeightToFirstAscent: !first,
      applyHeightToLastDescent: !last,
      leadingDistribution: TextLeadingDistribution.even,
    ),
  );

  /// Lines next to each other that read the same way are one part. A line
  /// that doesn't say goes with the one before it.
  List<(TextDirection, String)> _parts(BuildContext context) {
    final whole = ReadingDirectionScope.textDirectionOf(context, text);
    if (ReadingDirectionScope.settledOf(context) != null ||
        !_mayReadRightToLeft.hasMatch(text)) {
      return [(whole, text)];
    }
    final parts = <(TextDirection, StringBuffer)>[];
    var direction = whole;
    for (final line in text.split('\n')) {
      direction = switch (readsRightToLeft(line)) {
        null => direction,
        true => TextDirection.rtl,
        false => TextDirection.ltr,
      };
      if (parts.isNotEmpty && parts.last.$1 == direction) {
        parts.last.$2
          ..write('\n')
          ..write(line);
      } else {
        parts.add((direction, StringBuffer(line)));
      }
    }
    return [for (final (reads, lines) in parts) (reads, '$lines')];
  }
}

/// Any letter of the right-to-left scripts, or their mark.
final _mayReadRightToLeft = RegExp(
  r'[\u0590-\u08FF\u200F\uFB1D-\uFDFF\uFE70-\uFEFF\u{10800}-\u{10FFF}\u{1E800}-\u{1EFFF}]',
  unicode: true,
);
