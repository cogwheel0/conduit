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
  static const _barWidth = 3.0;

  const ComposerPromptColumn({
    super.key,
    required this.header,
    required this.body,
    required this.footer,
  });

  final List<Widget> header;
  final List<Widget> body;
  final List<Widget> footer;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: roomAboveMessageBox(context)),
    child: SheetColumn(
      header: header,
      body: (controller) => RawScrollbar(
        controller: controller,
        thumbVisibility: true,
        thumbColor: context.conduitTheme.textSecondary.withValues(alpha: 0.5),
        thickness: _barWidth,
        padding: EdgeInsets.zero,
        radius: const Radius.circular(2),
        child: SingleChildScrollView(
          controller: controller,
          // The bar lies over no word.
          padding: const EdgeInsetsDirectional.only(
            end: _barWidth + Spacing.xs,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: body,
          ),
        ),
      ),
      footer: footer,
    ),
  );
}
