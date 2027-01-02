part of 'adaptive_feedback.dart';

/// Material's action, no wider than the bar: Material gives a long label in large
/// text all the width it asks for, over the edge.
class _NoticeAction extends SnackBarAction {
  const _NoticeAction({
    required this.closes,
    required super.label,
    required super.onPressed,
    super.textColor,
  });

  /// Whether the bar's close button stands beside it.
  final bool closes;

  @override
  State<SnackBarAction> createState() => _NoticeActionState();
}

class _NoticeActionState extends State<SnackBarAction> {
  /// What a floating bar keeps free: before its message, and at either side of the
  /// action and of the close button.
  static const _sides = 16.0 + 2 * 8;
  static const _close = kMinInteractiveDimension + 2 * 16 / 12;

  @override
  Widget build(BuildContext context) {
    final action = widget as _NoticeAction;
    final taken =
        _noticeInsets(context).horizontal +
        // The bar keeps clear of these, and no longer tells of them in here.
        MediaQueryData.fromView(View.of(context)).padding.horizontal +
        _sides +
        (action.closes ? _close : 0);
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: max(0, MediaQuery.widthOf(context) - taken),
      ),
      child: SnackBarAction(
        label: action.label,
        textColor: action.textColor,
        onPressed: action.onPressed,
      ),
    );
  }
}
