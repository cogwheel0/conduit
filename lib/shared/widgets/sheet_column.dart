import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// A sheet's [header], its scrolling [body] and its [footer], in a height that
/// is bounded.
///
/// The header and the footer stay in sight while the body scrolls between
/// them. Where the space is too short for that, as in landscape or at a large
/// text size with the keyboard up, all three scroll together instead, so
/// nothing overflows and the footer is still reached by scrolling. [body] must
/// shrink-wrap its height (a `ListView` with `shrinkWrap: true`), since it is
/// laid out at its full height then.
class SheetColumn extends StatelessWidget {
  const SheetColumn({
    super.key,
    required this.header,
    required Widget this.body,
    this.footer = const [],
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
  }) : controller = null,
       bodyBuilder = null;

  /// For a sheet that is dragged to another height by [controller], which it
  /// fills. [bodyBuilder] gives its list the controller it is handed: none
  /// while all three scroll together, as the column has it then.
  const SheetColumn.draggable({
    super.key,
    required this.header,
    required ScrollController this.controller,
    required Widget Function(ScrollController? controller) this.bodyBuilder,
    this.footer = const [],
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
  }) : body = null;

  /// The scroll view that moves all three.
  static const scrollKey = Key('sheet-column-scroll');

  final List<Widget> header;
  final Widget? body;
  final ScrollController? controller;
  final Widget Function(ScrollController? controller)? bodyBuilder;
  final List<Widget> footer;

  /// What a drag does to the keyboard while all three scroll together.
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;

  /// The column's bound when it scrolls as one: a [Flexible] needs a finite
  /// one, and no body comes near it.
  static const _unpinnedMaximumHeight = 100000.0;

  /// Below this height all three scroll as one: a footer of two buttons, or one
  /// with an error, would leave the body too little room, or none at all. Large
  /// text makes the header and the footer higher.
  static double _minimumPinnedHeight(BuildContext context) =>
      300 * math.max(1, MediaQuery.textScalerOf(context).scale(1) / 1.3);

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final pinned = constraints.maxHeight >= _minimumPinnedHeight(context);
      final behavior = ScrollConfiguration.of(context);
      // Both layouts are the same tree, so switching between them as the
      // keyboard comes and goes keeps the state below and the focused field.
      // Pinned, the outer scroll view does not move and the column is held to
      // the sheet, so the body scrolls above the footer. Otherwise the column
      // takes its full height and scrolls as one; the body's own list then
      // takes no drags, so they scroll the whole sheet.
      return SingleChildScrollView(
        key: scrollKey,
        primary: false,
        controller: pinned ? null : controller,
        physics: pinned ? const NeverScrollableScrollPhysics() : null,
        keyboardDismissBehavior: keyboardDismissBehavior,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: pinned ? constraints.maxHeight : _unpinnedMaximumHeight,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ...header,
              Flexible(
                fit: pinned && controller != null
                    ? FlexFit.tight
                    : FlexFit.loose,
                child: ScrollConfiguration(
                  behavior: pinned
                      ? behavior
                      : behavior.copyWith(
                          scrollbars: false,
                          physics: const NeverScrollableScrollPhysics(),
                        ),
                  child: body ?? bodyBuilder!(pinned ? controller : null),
                ),
              ),
              ...footer,
            ],
          ),
        ),
      );
    },
  );
}
