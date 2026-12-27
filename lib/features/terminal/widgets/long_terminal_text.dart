import 'dart:async';
import 'dart:math' as math;

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/text_pieces.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// The longest text, in characters, that a file's preview lays out whole.
const int kLongTerminalText = 100 * 1000;

/// A long file's text, whose lines are made as they are shown. What is on the
/// screen can be selected and copied; Copy takes the whole file, in the place
/// of Select All, which could only take the lines there are.
class LongTerminalText extends StatefulWidget {
  const LongTerminalText({super.key, required this.text});

  final String text;

  @override
  State<LongTerminalText> createState() => _LongTerminalTextState();
}

/// Why the clipboard did not take the text.
enum _Refusal { tooLong, other }

class _LongTerminalTextState extends State<LongTerminalText> {
  late List<TextPiece> _pieces = textPieces(widget.text);
  final _joined = _JoinedPieces();
  bool _copied = false;
  _Refusal? _refusal;
  Timer? _copiedShown;

  @override
  void didUpdateWidget(LongTerminalText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _pieces = textPieces(widget.text);
  }

  @override
  void dispose() {
    _copiedShown?.cancel();
    _joined.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    _Refusal? refusal;
    try {
      await Clipboard.setData(ClipboardData(text: sanitizeUtf16(widget.text)));
    } on PlatformException catch (error) {
      // Android's takes about a megabyte, less while the app hands other
      // things over, so only trying tells.
      refusal = '${error.message}'.contains('TransactionTooLarge')
          ? _Refusal.tooLong
          : _Refusal.other;
      DebugLogger.warning(
        'copy-failed',
        scope: 'terminal/files',
        data: {'code': error.code, 'characters': widget.text.length},
      );
    }
    if (!mounted) return;
    _copiedShown?.cancel();
    setState(() {
      _copied = refusal == null;
      _refusal = refusal;
    });
    if (refusal != null) return;
    unawaited(ConduitHaptics.lightImpact());
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        AppLocalizations.of(context)!.copied,
        Directionality.of(context),
      ),
    );
    _copiedShown = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final style = AppTypography.codeStyle.copyWith(color: theme.codeText);
    return SizedBox(
      width: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 360,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: theme.codeBackground,
              borderRadius: BorderRadius.circular(AppBorderRadius.standard),
              border: Border.all(color: theme.codeBorder),
            ),
            child: AdaptiveSelectionArea(
              selectsAll: false,
              child: SelectionContainer(
                delegate: _joined,
                child: ListView.builder(
                  primary: false,
                  padding: const EdgeInsets.all(Spacing.md),
                  itemCount: _pieces.length,
                  itemBuilder: (context, index) => _Piece(
                    text: widget.text,
                    piece: _pieces[index],
                    style: style,
                  ),
                ),
              ),
            ),
          ),
          if (_refusal case final refusal?)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.sm),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  switch (refusal) {
                    _Refusal.tooLong => l10n.terminalFileTooLongToCopy,
                    _Refusal.other => l10n.errorMessage,
                  },
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.error,
                  ),
                ),
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: ConduitTextButton(
              text: _copied ? l10n.copied : l10n.copy,
              onPressed: _copy,
            ),
          ),
        ],
      ),
    );
  }
}

/// Stands for the line break between two pieces until what is selected of
/// them is joined: two first halves of a surrogate pair, which stand beside
/// each other in no text that is shown ([sanitizeUtf16]). One alone begins
/// characters there are.
const _break = '\uD800\uD800';

class _Piece extends StatefulWidget {
  const _Piece({required this.text, required this.piece, required this.style});

  final String text;
  final TextPiece piece;
  final TextStyle style;

  @override
  State<_Piece> createState() => _PieceState();
}

class _PieceState extends State<_Piece> {
  late final _selected = _PieceSelection(() => widget.piece.breaks);

  @override
  void dispose() {
    _selected.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionContainer(
    delegate: _selected,
    child: Text(
      sanitizeUtf16(
        widget.text.substring(widget.piece.start, widget.piece.end),
      ),
      style: widget.style,
    ),
  );
}

/// What is selected of a piece, with its line break if the selection reaches
/// it: Flutter joins the texts it copies with nothing between them.
final class _PieceSelection extends StaticSelectionContainerDelegate {
  _PieceSelection(this._breaks);

  final bool Function() _breaks;

  @override
  SelectedContent? getSelectedContent() {
    final content = super.getSelectedContent();
    final range = getSelection();
    if (content == null || range == null || !_breaks()) return content;
    return math.max(range.startOffset, range.endOffset) == contentLength
        ? SelectedContent(plainText: '${content.plainText}$_break')
        : content;
  }
}

/// All that is selected: with the line breaks between pieces, not one after
/// the last.
final class _JoinedPieces extends StaticSelectionContainerDelegate {
  @override
  SelectedContent? getSelectedContent() {
    var text = super.getSelectedContent()?.plainText;
    if (text == null) return null;
    if (text.endsWith(_break)) {
      text = text.substring(0, text.length - _break.length);
    }
    return SelectedContent(plainText: text.replaceAll(_break, '\n'));
  }
}
