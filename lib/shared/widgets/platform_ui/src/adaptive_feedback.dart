import 'dart:async';
import 'dart:math';

import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../theme/color_tokens.dart';
import '../../../theme/theme_extensions.dart';
import 'adaptive_glass_controls.dart';
import 'platform_ui_capabilities.dart';
import 'placeholder_caret_gap.dart';
import 'popup_anchor.dart';
import 'ios_text_magnifier.dart';

enum AdaptiveSnackBarType { info, success, warning, error }

class AdaptiveSnackBar {
  AdaptiveSnackBar._();

  /// The message on an overlay, and the overlay.
  static OverlayEntry? _activeEntry;
  static OverlayState? _activeOverlay;

  /// Android's messages behind that one, which wait their turn as Material's
  /// own do: one can hold the only Undo.
  static final List<_QueuedNotice> _queued = [];

  /// Shows [message]. What it returns takes the message away again: nothing
  /// happens once it has gone by itself, and nothing for iOS's own toast.
  ///
  /// [maxLines] is for a message with words that are not the app's, which can
  /// be any length: what does not fit is neither shown nor read out.
  static VoidCallback show(
    BuildContext context, {
    required String message,
    AdaptiveSnackBarType type = AdaptiveSnackBarType.info,
    Duration duration = const Duration(seconds: 4),
    String? action,
    VoidCallback? onActionPressed,
    int? maxLines,
  }) {
    // A navigator's own context (kept by callers whose page may be gone by
    // the time they report) sits above that navigator's overlay.
    final contextOverlay = Overlay.maybeOf(context);
    final nativeDuration = _nativeDuration(duration);
    if (PlatformUiCapabilities.usesNativeIOS26 &&
        contextOverlay != null &&
        action == null &&
        maxLines == null &&
        nativeDuration != null) {
      final style = switch (type) {
        AdaptiveSnackBarType.info => CNToastStyle.info,
        AdaptiveSnackBarType.success => CNToastStyle.success,
        AdaptiveSnackBarType.warning => CNToastStyle.warning,
        AdaptiveSnackBarType.error => CNToastStyle.error,
      };
      CNToast.show(
        context: context,
        message: message,
        position: CNToastPosition.top,
        duration: nativeDuration,
        style: style,
      );
      return _nothing;
    }

    if (!PlatformUiCapabilities.isIOS) {
      // What waits its turn there goes first, also once the popup has closed.
      final busy = (_activeOverlay?.mounted ?? false) && _activeEntry != null;
      final over = busy ? _activeOverlay : _overPopup(context);
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (over == null && messenger == null) return _nothing;
      // Only the one on screen can be closed: one still waiting behind
      // another, or sliding in, closes as soon as it is there.
      var visible = false;
      var unwanted = false;
      var gone = false;
      late final ScaffoldFeatureController<SnackBar, SnackBarClosedReason> bar;
      void close() {
        unwanted = true;
        if (visible && !gone && messenger!.mounted) bar.close();
      }

      final status = _statusColors(context, type);
      // All of [context] now: one that waits its turn can outlast it.
      //
      // Material keeps one with an action until it is used, over whatever
      // is at the bottom of the screen: a chat's message field. Only a
      // screen reader's user needs that long to reach the action.
      final persist =
          action != null && MediaQuery.accessibleNavigationOf(context);
      final background =
          status?.base ??
          switch (type) {
            AdaptiveSnackBarType.info => Theme.of(
              context,
            ).snackBarTheme.backgroundColor,
            AdaptiveSnackBarType.success => Colors.green.shade700,
            AdaptiveSnackBarType.warning => Colors.orange.shade700,
            AdaptiveSnackBarType.error => Colors.red.shade700,
          };
      SnackBar snackBar({VoidCallback? dismiss}) => SnackBar(
        onVisible: () {
          visible = true;
          if (unwanted) close();
        },
        content: _NoticeText(
          message,
          style: status == null ? null : TextStyle(color: status.onBase),
          maxLines: maxLines,
        ),
        duration: duration,
        persist: persist,
        // Its own way out ends in a scaffold.
        dismissDirection: over == null ? null : DismissDirection.none,
        backgroundColor: background,
        action: action == null
            ? null
            : SnackBarAction(
                label: action,
                textColor: status?.onBase,
                onPressed: () {
                  dismiss?.call();
                  onActionPressed?.call();
                },
              ),
      );
      if (over != null) {
        final notice = _QueuedNotice(
          over,
          (dismiss) => _SnackBarOverPopup(
            bar: snackBar(dismiss: dismiss),
            onDismiss: dismiss,
          ),
        );
        if (!busy) {
          // The page's own lies under the popup, and would still be there
          // once that closes.
          messenger?.hideCurrentSnackBar();
          _queued.clear();
        }
        _queued.add(notice);
        if (!busy) _showQueued();
        return () {
          if (!_queued.remove(notice)) notice.dismiss?.call();
        };
      }
      bar = messenger!.showSnackBar(snackBar());
      bar.closed.then((_) => gone = true).ignore();
      return close;
    }

    final overlay = contextOverlay ?? Navigator.maybeOf(context)?.overlay;
    if (overlay == null) return _nothing;
    return _insert(
      overlay,
      (dismiss) => _IOSBanner(
        message: message,
        type: type,
        duration: duration,
        action: action,
        onActionPressed: onActionPressed,
        maxLines: maxLines,
        onDismiss: dismiss,
      ),
    );
  }

  /// Puts a message on [overlay] in place of the one there, and gives what
  /// takes it away.
  static VoidCallback _insert(
    OverlayState overlay,
    Widget Function(VoidCallback dismiss) build,
  ) {
    _removeActiveEntry();
    late final OverlayEntry entry;
    // The active one is the only one there: removed once, before its first
    // frame too.
    void dismiss() {
      if (!identical(_activeEntry, entry)) return;
      _removeActiveEntry();
      _showQueued();
    }

    entry = OverlayEntry(builder: (_) => build(dismiss));
    _activeEntry = entry;
    _activeOverlay = overlay;
    overlay.insert(entry);
    return dismiss;
  }

  static void _showQueued() {
    if (_queued.isEmpty) return;
    final next = _queued.removeAt(0);
    if (!next.overlay.mounted) return _queued.clear();
    next.dismiss = _insert(next.overlay, next.build);
  }

  static void _removeActiveEntry() {
    final entry = _activeEntry;
    _activeEntry = null;
    entry?.remove();
  }

  /// Where a message shows above the sheet, dialog or menu that lies over the
  /// page, null when none does. Material draws it in the page's own scaffold,
  /// under all of them.
  static OverlayState? _overPopup(BuildContext context) {
    final root = Navigator.maybeOf(context, rootNavigator: true);
    for (final navigator in {Navigator.maybeOf(context), root}) {
      Route<dynamic>? top;
      navigator?.popUntil((route) {
        top = route;
        return true;
      });
      if (top is PopupRoute) return root?.overlay;
    }
    return null;
  }

  /// Takes away the message on screen and those waiting behind it. Not iOS's
  /// own toast.
  static void clear(BuildContext context) {
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    _queued.clear();
    _removeActiveEntry();
  }

  static void _nothing() {}

  /// Palette-driven status colors, or null outside a Conduit theme.
  static StatusColors? _statusColors(
    BuildContext context,
    AdaptiveSnackBarType type,
  ) {
    final palette = Theme.of(context)
        .extension<ConduitThemeExtension>()
        ?.statusPalette;
    if (palette == null) return null;
    return switch (type) {
      AdaptiveSnackBarType.info => palette.info,
      AdaptiveSnackBarType.success => palette.success,
      AdaptiveSnackBarType.warning => palette.warning,
      AdaptiveSnackBarType.error => palette.destructive,
    };
  }

  static CNToastDuration? _nativeDuration(Duration value) {
    if (value == const Duration(seconds: 2)) return CNToastDuration.short;
    if (value == const Duration(milliseconds: 3500)) {
      return CNToastDuration.medium;
    }
    if (value == const Duration(seconds: 5)) return CNToastDuration.long;
    return null;
  }
}

/// A message on Android that waits for its turn on [overlay].
class _QueuedNotice {
  _QueuedNotice(this.overlay, this.build);

  final OverlayState overlay;
  final Widget Function(VoidCallback dismiss) build;

  /// Takes it away, once shown.
  VoidCallback? dismiss;
}

/// [message], cut where [maxLines] end. An ellipsis of the text's own would
/// leave a screen reader the whole of it.
class _NoticeText extends StatelessWidget {
  const _NoticeText(this.message, {this.style, this.maxLines});

  final String message;
  final TextStyle? style;
  final int? maxLines;

  @override
  Widget build(BuildContext context) => maxLines == null
      ? Text(message, style: style)
      : LayoutBuilder(
          builder: (context, constraints) => Text(
            _shown(context, constraints.maxWidth),
            style: style,
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
          ),
        );

  String _shown(BuildContext context, double width) {
    var measured = DefaultTextStyle.of(context).style.merge(style);
    if (MediaQuery.boldTextOf(context)) {
      measured = measured.copyWith(fontWeight: FontWeight.bold);
    }
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: maxLines,
    );
    bool fits(String text) {
      painter
        ..text = TextSpan(text: text, style: measured)
        ..layout(maxWidth: width);
      return !painter.didExceedMaxLines;
    }

    try {
      if (fits(message)) return message;
      final characters = message.characters;
      String cut(int count) => '${characters.take(count).string.trimRight()}…';
      var (fitting, tooMany) = (0, characters.length);
      while (tooMany - fitting > 1) {
        final count = (fitting + tooMany) ~/ 2;
        fits(cut(count)) ? fitting = count : tooMany = count;
      }
      return cut(fitting);
    } finally {
      painter.dispose();
    }
  }
}

/// Material's own [bar], shown without a scaffold.
class _SnackBarOverPopup extends StatefulWidget {
  const _SnackBarOverPopup({required this.bar, required this.onDismiss});

  final SnackBar bar;
  final VoidCallback onDismiss;

  @override
  State<_SnackBarOverPopup> createState() => _SnackBarOverPopupState();
}

class _SnackBarOverPopupState extends State<_SnackBarOverPopup>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation =
      SnackBar.createAnimationController(vsync: this);
  late final SnackBar _bar = widget.bar.withAnimation(_animation);
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _animation.forward();
    if (!widget.bar.persist) {
      _timer = Timer(widget.bar.duration, () async {
        await _animation.reverse();
        if (mounted) widget.onDismiss();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: Align(
      alignment: Alignment.bottomCenter,
      child: SafeArea(
        top: false,
        child: Dismissible(
          key: ObjectKey(_bar),
          direction: DismissDirection.down,
          resizeDuration: null,
          onDismissed: (_) => widget.onDismiss(),
          // The bar closes itself with the messenger above it, which is not to
          // be the page's.
          child: ScaffoldMessenger(child: _bar),
        ),
      ),
    ),
  );
}

class _IOSBanner extends StatefulWidget {
  const _IOSBanner({
    required this.message,
    required this.type,
    required this.duration,
    required this.onDismiss,
    this.action,
    this.onActionPressed,
    this.maxLines,
  });

  final String message;
  final AdaptiveSnackBarType type;
  final Duration duration;
  final String? action;
  final VoidCallback? onActionPressed;
  final int? maxLines;
  final VoidCallback onDismiss;

  @override
  State<_IOSBanner> createState() => _IOSBannerState();
}

class _IOSBannerState extends State<_IOSBanner> {
  static const double _iconSize = 20;
  static const double _gap = 10;
  static const double _minimumAction = 36;

  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.duration, widget.onDismiss);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// Whether the action goes under the message in a row of [width]: beside it,
  /// the two don't fit on one line, and it would take more than a third of the
  /// row, as on the native chat page (`ChatNoticeCapsule`).
  bool _actionGoesUnder(BuildContext context, double width, TextStyle style) {
    final weight = MediaQuery.boldTextOf(context) ? FontWeight.bold : null;
    double widthOf(String text, TextStyle style) => TextPainter.computeWidth(
      text: TextSpan(
        text: text,
        style: style.copyWith(fontWeight: weight),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    );

    final action = max(
      _minimumAction,
      _gap +
          widthOf(
            widget.action!,
            CupertinoTheme.of(context).textTheme.actionTextStyle,
          ),
    );
    final message =
        _iconSize +
        _gap +
        widthOf(
          widget.message,
          DefaultTextStyle.of(context).style.merge(style),
        );
    return message + action > width && action > width / 3;
  }

  @override
  Widget build(BuildContext context) {
    final conduitTheme = Theme.of(context).extension<ConduitThemeExtension>();
    final style = TextStyle(
      color:
          conduitTheme?.textPrimary ??
          CupertinoColors.label.resolveFrom(context),
    );
    final bannerColor =
        conduitTheme?.surfaceContainerHighest ??
        CupertinoColors.secondarySystemBackground.resolveFrom(context);
    final statusColor = AdaptiveSnackBar._statusColors(
      context,
      widget.type,
    )?.base;
    // Palette status colors are tuned as fills; the icon sits on the banner,
    // so keep its hue but reach the 3:1 non-text contrast minimum.
    final tint = statusColor != null
        ? withMinContrast(statusColor, bannerColor, 3)
        : switch (widget.type) {
            AdaptiveSnackBarType.info => CupertinoColors.systemBlue,
            AdaptiveSnackBarType.success => CupertinoColors.systemGreen,
            AdaptiveSnackBarType.warning => CupertinoColors.systemOrange,
            AdaptiveSnackBarType.error => CupertinoColors.systemRed,
          };
    final icon = switch (widget.type) {
      AdaptiveSnackBarType.info => CupertinoIcons.info_circle_fill,
      AdaptiveSnackBarType.success => CupertinoIcons.check_mark_circled_solid,
      AdaptiveSnackBarType.warning =>
        CupertinoIcons.exclamationmark_triangle_fill,
      AdaptiveSnackBarType.error => CupertinoIcons.xmark_circle_fill,
    };
    return Positioned(
      top: 8,
      left: 12,
      right: 12,
      child: SafeArea(
        bottom: false,
        child: Semantics(
          liveRegion: true,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: PlatformUiCapabilities.usesNativeIOS26
                  ? null
                  : bannerColor,
              borderRadius: BorderRadius.circular(14),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x26000000),
                  blurRadius: 18,
                  offset: Offset(0, 6),
                ),
              ],
            ),
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                if (PlatformUiCapabilities.usesNativeIOS26)
                  Positioned.fill(
                    child: AdaptiveGlassBackdrop(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  child: LayoutBuilder(
                    builder: (context, row) {
                      final words = Row(
                        children: [
                          Icon(icon, color: tint, size: _iconSize),
                          const SizedBox(width: _gap),
                          Expanded(
                            child: _NoticeText(
                              widget.message,
                              style: style,
                              maxLines: widget.maxLines,
                            ),
                          ),
                        ],
                      );
                      final action = widget.action;
                      if (action == null) return words;
                      final button = CupertinoButton(
                        padding: const EdgeInsets.only(left: _gap),
                        minimumSize: const Size.square(_minimumAction),
                        onPressed: () {
                          widget.onActionPressed?.call();
                          widget.onDismiss();
                        },
                        child: Text(action, textAlign: TextAlign.end),
                      );
                      if (_actionGoesUnder(context, row.maxWidth, style)) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [words, button],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: words),
                          button,
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

enum AlertActionStyle {
  defaultAction,
  cancel,
  destructive,
  primary,
  secondary,
  success,
  warning,
  info,
  disabled,
}

class AlertAction {
  const AlertAction({
    required this.title,
    required this.onPressed,
    this.style = AlertActionStyle.defaultAction,
    this.enabled = true,
  });

  final String title;
  final VoidCallback onPressed;
  final AlertActionStyle style;
  final bool enabled;
}

class AdaptiveAlertDialogInput {
  const AdaptiveAlertDialogInput({
    required this.placeholder,
    this.initialValue,
    this.keyboardType,
    this.obscureText = false,
    this.autocorrect = true,
    this.maxLines = 1,
    this.maxLength,
  });

  final String placeholder;
  final String? initialValue;
  final TextInputType? keyboardType;
  final bool obscureText;
  final bool autocorrect;
  final int maxLines;
  final int? maxLength;
}

class AdaptiveAlertDialog {
  AdaptiveAlertDialog._();

  /// [goesWithPage] keeps it a route of the app's, so that it closes with the
  /// page it is over: iOS 26's own alert stays until it is answered.
  static Future<void> show({
    required BuildContext context,
    required String title,
    String? message,
    required List<AlertAction> actions,
    bool goesWithPage = false,
  }) async {
    // CNAlert opens in the app theme's brightness (read through
    // LegacyDesignCompatibility), so a forced light or dark theme stays native.
    if (!goesWithPage &&
        PlatformUiCapabilities.usesNativeIOS26 &&
        actions.any(_isEnabled) &&
        actions.where((a) => a.style == AlertActionStyle.cancel).length <= 1 &&
        actions.where((a) => a.style == AlertActionStyle.primary).length <= 1) {
      final presentedActions = List<AlertAction>.of(actions);
      final result = await CNAlert.show<int>(
        context: context,
        title: title,
        message: message,
        actions: [
          for (var index = 0; index < presentedActions.length; index++)
            CNAlertAction(
              label: presentedActions[index].title,
              value: index,
              isCancel:
                  presentedActions[index].style == AlertActionStyle.cancel,
              isDefault:
                  presentedActions[index].style == AlertActionStyle.primary,
              isDestructive:
                  presentedActions[index].style == AlertActionStyle.destructive,
              enabled: _isEnabled(presentedActions[index]),
            ),
        ],
      );
      if (!context.mounted) return;
      final index = result?.value;
      if (index != null && _isEnabled(presentedActions[index])) {
        presentedActions[index].onPressed();
      }
      return;
    }
    if (PlatformUiCapabilities.isIOS) {
      await showCupertinoDialog<void>(
        context: context,
        anchorPoint: popupAnchorOf(context),
        builder: (dialogContext) => CupertinoAlertDialog(
          title: Text(title),
          content: message == null ? null : Text(message),
          actions: [
            for (final action in actions)
              CupertinoDialogAction(
                onPressed:
                    !action.enabled || action.style == AlertActionStyle.disabled
                    ? null
                    : () {
                        Navigator.of(dialogContext).pop();
                        action.onPressed();
                      },
                isDefaultAction: action.style == AlertActionStyle.primary,
                isDestructiveAction:
                    action.style == AlertActionStyle.destructive,
                child: Text(action.title),
              ),
          ],
        ),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      anchorPoint: popupAnchorOf(context),
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: message == null ? null : Text(message),
        actions: [
          for (final action in actions)
            TextButton(
              style: action.style == AlertActionStyle.destructive
                  ? TextButton.styleFrom(
                      foregroundColor: Theme.of(dialogContext)
                          .colorScheme
                          .error,
                    )
                  : null,
              onPressed:
                  !action.enabled || action.style == AlertActionStyle.disabled
                  ? null
                  : () {
                      Navigator.of(dialogContext).pop();
                      action.onPressed();
                    },
              child: Text(action.title),
            ),
        ],
      ),
    );
  }

  static bool _isEnabled(AlertAction action) =>
      action.enabled && action.style != AlertActionStyle.disabled;

  static Future<String?> inputShow({
    required BuildContext context,
    required String title,
    String? message,
    required List<AlertAction> actions,
    required AdaptiveAlertDialogInput input,
  }) async {
    final controller = TextEditingController(text: input.initialValue);
    ModalRoute<dynamic>? dialogRoute;
    try {
      if (PlatformUiCapabilities.isIOS) {
        return await showCupertinoDialog<String?>(
          context: context,
          anchorPoint: popupAnchorOf(context),
          builder: (dialogContext) {
            dialogRoute = ModalRoute.of(dialogContext);
            return CupertinoAlertDialog(
              title: Text(title),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (message != null) Text(message),
                  const SizedBox(height: 10),
                  CupertinoTextField(
                    magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                    controller: controller,
                    placeholder: placeholderClearOfCaret(input.placeholder),
                    keyboardType: input.keyboardType,
                    obscureText: input.obscureText,
                    autocorrect: input.autocorrect,
                    enableSuggestions: input.autocorrect,
                    smartDashesType: input.autocorrect
                        ? null
                        : SmartDashesType.disabled,
                    smartQuotesType: input.autocorrect
                        ? null
                        : SmartQuotesType.disabled,
                    maxLength: input.maxLength,
                    maxLines: input.maxLines,
                    autofocus: true,
                  ),
                ],
              ),
              actions: [
                for (final action in actions)
                  CupertinoDialogAction(
                    onPressed:
                        !action.enabled ||
                            action.style == AlertActionStyle.disabled
                        ? null
                        : () {
                            final isCancel =
                                action.style == AlertActionStyle.cancel;
                            Navigator.of(dialogContext)
                                .pop(isCancel ? null : controller.text);
                            action.onPressed();
                          },
                    isDefaultAction: action.style == AlertActionStyle.primary,
                    isDestructiveAction:
                        action.style == AlertActionStyle.destructive,
                    child: Text(action.title),
                  ),
              ],
            );
          },
        );
      }
      return await showDialog<String?>(
        context: context,
        anchorPoint: popupAnchorOf(context),
        builder: (dialogContext) {
          dialogRoute = ModalRoute.of(dialogContext);
          return AlertDialog(
            title: Text(title),
            content: TextField(
              magnifierConfiguration: nativeIosTextMagnifierConfiguration,
              controller: controller,
              keyboardType: input.keyboardType,
              obscureText: input.obscureText,
              autocorrect: input.autocorrect,
              enableSuggestions: input.autocorrect,
              smartDashesType: input.autocorrect
                  ? null
                  : SmartDashesType.disabled,
              smartQuotesType: input.autocorrect
                  ? null
                  : SmartQuotesType.disabled,
              maxLength: input.maxLength,
              maxLines: input.maxLines,
              autofocus: true,
              decoration: InputDecoration(hintText: input.placeholder),
            ),
            actions: [
              for (final action in actions)
                TextButton(
                  style: action.style == AlertActionStyle.destructive
                      ? TextButton.styleFrom(
                          foregroundColor: Theme.of(dialogContext)
                              .colorScheme
                              .error,
                        )
                      : null,
                  onPressed:
                      !action.enabled ||
                          action.style == AlertActionStyle.disabled
                      ? null
                      : () {
                          Navigator.of(dialogContext).pop(
                            action.style == AlertActionStyle.cancel
                                ? null
                                : controller.text,
                          );
                          action.onPressed();
                        },
                  child: Text(action.title),
                ),
            ],
          );
        },
      );
    } finally {
      // Pop completes before the closing animation unmounts the text field.
      await dialogRoute?.completed;
      controller.dispose();
    }
  }
}
