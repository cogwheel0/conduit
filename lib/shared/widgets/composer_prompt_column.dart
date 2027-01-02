import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart';
import 'room_above_message_box.dart';
import 'sheet_column.dart';

/// What a prompt card above the message box asks, its [body], between its
/// [header] and the [footer] that answers it.
///
/// A card is never higher than its room, so what it asks can't begin off the
/// screen with the answer in sight. The body scrolls, and shows by its bar that
/// there is more. Where header and footer alone need most of the room, all of
/// it scrolls, the header first.
class ComposerPromptColumn extends StatelessWidget {
  const ComposerPromptColumn({
    super.key,
    required this.header,
    required this.body,
    required this.footer,
    this.mostBody = double.infinity,
  });

  final List<Widget> header;
  final List<Widget> body;
  final List<Widget> footer;

  /// The most height the body takes while it scrolls by itself.
  final double mostBody;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: roomAboveMessageBox(context)),
    child: SheetColumn(
      // Three lines of what is asked.
      leastBody: 54,
      bar: (controller, child) => _Bar(controller: controller, child: child),
      header: header,
      body: (controller) => LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(
            // Without a limit all of the card scrolls, and the body can't.
            maxHeight: constraints.hasBoundedHeight
                ? mostBody
                : double.infinity,
          ),
          child: _Bar(
            controller: controller,
            child: SingleChildScrollView(
              controller: controller,
              // The bar lies over no word.
              padding: const EdgeInsetsDirectional.only(
                end: _Bar.width + Spacing.xs,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: body,
              ),
            ),
          ),
        ),
      ),
      footer: footer,
    ),
  );
}

/// Says that there is more, wherever something scrolls.
class _Bar extends StatelessWidget {
  static const width = 3.0;

  const _Bar({required this.controller, required this.child});

  final ScrollController controller;
  final Widget child;

  @override
  Widget build(BuildContext context) => RawScrollbar(
    controller: controller,
    thumbVisibility: true,
    thumbColor: context.conduitTheme.textSecondary.withValues(alpha: 0.5),
    thickness: width,
    padding: EdgeInsets.zero,
    radius: const Radius.circular(2),
    child: child,
  );
}
