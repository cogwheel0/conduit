part of 'note_editor_page.dart';

/// How the note's text is formatted, over the keyboard. Its colour goes up to the edges
/// of the screen, its buttons keep clear of them.
class _FormattingToolbar extends StatelessWidget {
  const _FormattingToolbar({required this.controller, required this.theme});

  final FleatherController controller;
  final FleatherThemeData theme;

  @override
  Widget build(BuildContext context) {
    final colors = context.conduitTheme;
    return Material(
      color: colors.surfaceContainer,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: colors.cardBorder,
                width: BorderWidth.thin,
              ),
            ),
          ),
          child: FleatherTheme(
            data: theme,
            // Markdown is the canonical stored format, so hide every control
            // whose result markdown can't represent — otherwise the user
            // applies formatting that silently vanishes on save/reopen.
            // Dropped: underline, text/background colour, alignment,
            // indentation, and text direction. Kept: bold, italic,
            // strikethrough, inline code, headings, lists (incl. checkboxes),
            // code blocks, quotes, links, and horizontal rules.
            child: FleatherToolbar.basic(
              controller: controller,
              hideUnderLineButton: true,
              hideBackgroundColor: true,
              hideForegroundColor: true,
              hideAlignment: true,
              hideIndentation: true,
              hideDirection: true,
            ),
          ),
        ),
      ),
    );
  }
}
