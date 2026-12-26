part of 'modern_chat_input.dart';

/// Keeps a native composer button's platform-view widget stable while only
/// unrelated composer state changes. The callback deliberately dereferences
/// the latest widget so a new closure does not force UIKit reconfiguration.
class _StableNativeComposerIconButton extends StatefulWidget {
  const _StableNativeComposerIconButton({
    super.key,
    required this.onPressed,
    required this.enabled,
    required this.symbol,
    required this.style,
    required this.color,
    required this.size,
    required this.dimension,
  });

  final VoidCallback? onPressed;
  final bool enabled;
  final SFSymbol symbol;
  final AdaptiveButtonStyle style;
  final Color color;
  final AdaptiveButtonSize size;
  final double dimension;

  @override
  State<_StableNativeComposerIconButton> createState() =>
      _StableNativeComposerIconButtonState();
}

class _StableNativeComposerIconButtonState
    extends State<_StableNativeComposerIconButton> {
  late Widget _nativeControl = _buildNativeControl();

  @override
  void didUpdateWidget(covariant _StableNativeComposerIconButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled ||
        oldWidget.symbol.name != widget.symbol.name ||
        oldWidget.symbol.size != widget.symbol.size ||
        oldWidget.symbol.color != widget.symbol.color ||
        oldWidget.style != widget.style ||
        oldWidget.color != widget.color ||
        oldWidget.size != widget.size ||
        oldWidget.dimension != widget.dimension) {
      _nativeControl = _buildNativeControl();
    }
  }

  void _handlePressed() => widget.onPressed?.call();

  Widget _buildNativeControl() {
    return AdaptiveButton.sfSymbol(
      onPressed: _handlePressed,
      enabled: widget.enabled,
      sfSymbol: widget.symbol,
      style: widget.style,
      color: widget.color,
      size: widget.size,
      minSize: Size.square(widget.dimension),
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(widget.dimension),
      useSmoothRectangleBorder: false,
    );
  }

  @override
  Widget build(BuildContext context) => _nativeControl;
}
