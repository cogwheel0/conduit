part of 'assistant_message_widget.dart';

class _AssistantFooterAction {
  const _AssistantFooterAction({
    required this.id,
    required this.icon,
    required this.label,
    required this.sfSymbol,
    this.onTap,
    this.playsOwnFeedback = false,
  });

  final String id;
  final IconData icon;
  final String label;
  final String sfSymbol;
  final VoidCallback? onTap;

  /// Whether the action confirms itself (Copy's checkmark and tap), so the
  /// button skips its generic selection haptic.
  final bool playsOwnFeedback;
}

/// What an answer's text has to copy or share. The footer is built again and
/// again: this keeps the answers, and not a cleaned copy of the text, which is
/// prepared only once it is used.
class _TextToCopy {
  String? _source;
  bool? _hasWords;
  bool? _hasThinking;

  void _of(String text) {
    if (text == _source) return;
    _source = text;
    _hasWords = _hasThinking = null;
  }

  bool holdsWords(String text) {
    _of(text);
    return _hasWords ??= ConduitMarkdownPreprocessor.hasClipboardText(text);
  }

  bool holdsThinking(String text) {
    _of(text);
    return _hasThinking ??= hasThinking(text);
  }
}
