import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../theme/conduit_button_styles.dart';
import '../theme/conduit_input_styles.dart';
import '../theme/theme_extensions.dart';
import '../services/enhanced_accessibility_service.dart';
import '../../core/services/haptic_service.dart';

import 'package:conduit/l10n/app_localizations.dart';

part 'accessible_form_field.dart';
part 'conduit_button_row.dart';

/// Unified component library following Conduit design patterns
/// This provides consistent, reusable UI components throughout the app

// =============================================================================
// FLOATING APP BAR COMPONENTS
// =============================================================================

/// A pill-shaped container for floating app bar elements.
/// Used for back buttons, titles, and action buttons in the floating app bar.
class FloatingAppBarPill extends StatelessWidget {
  final Widget child;
  final bool isCircular;

  const FloatingAppBarPill({
    super.key,
    required this.child,
    this.isCircular = false,
  });

  @override
  Widget build(BuildContext context) {
    final borderRadius = isCircular
        ? BorderRadius.circular(100)
        : BorderRadius.circular(AppBorderRadius.pill);

    final surfaceChild = isCircular
        ? SizedBox(width: 44, height: 44, child: Center(child: child))
        : child;

    final theme = context.conduitTheme;
    if (PlatformUiCapabilities.usesNativeIOS26) {
      return Stack(
        fit: StackFit.passthrough,
        children: [
          Positioned.fill(
            child: AdaptiveGlassBackdrop(borderRadius: borderRadius),
          ),
          surfaceChild,
        ],
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: theme.surfaceContainerHighest,
        borderRadius: borderRadius,
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: surfaceChild,
    );
  }
}

/// A floating app bar with gradient background and pill-shaped elements.
/// Provides a consistent app bar style across the app.
///
/// Supports:
/// - Simple title with optional leading/actions
/// - Custom title widget for complex layouts
/// - Bottom widget for search bars or other content
/// - Flexible actions positioning
class FloatingAppBar extends StatelessWidget implements PreferredSizeWidget {
  /// Leading widget (typically a back button or menu button)
  final Widget? leading;

  /// Title widget - can be a simple [FloatingAppBarTitle] or custom widget
  final Widget title;

  /// Action widgets displayed on the right side
  final List<Widget>? actions;

  /// Bottom widget displayed below the main row (e.g., search bar)
  final Widget? bottom;

  /// Height of the bottom widget (used for preferredSize calculation)
  final double bottomHeight;

  /// Whether to show a trailing spacer when there's a leading widget but no actions
  /// Set to false if you want the title to use all available space
  final bool balanceLeading;

  const FloatingAppBar({
    super.key,
    this.leading,
    required this.title,
    this.actions,
    this.bottom,
    this.bottomHeight = 0,
    this.balanceLeading = true,
  });

  @override
  Size get preferredSize => Size.fromHeight(kTextTabBarHeight + bottomHeight);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final overlayStyle = theme.appBarTheme.systemOverlayStyle;

    Widget bar = Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const [0.0, 0.4, 1.0],
          colors: [
            theme.scaffoldBackgroundColor,
            theme.scaffoldBackgroundColor.withValues(alpha: 0.85),
            theme.scaffoldBackgroundColor.withValues(alpha: 0.0),
          ],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: kTextTabBarHeight,
              child: Row(
                children: [
                  // Leading
                  if (leading != null)
                    Padding(
                      padding: const EdgeInsets.only(
                        left: Spacing.inputPadding,
                      ),
                      child: Center(child: leading),
                    )
                  else
                    const SizedBox(width: Spacing.inputPadding),
                  // Title centered
                  Expanded(child: Center(child: title)),
                  // Actions or trailing spacer
                  if (actions != null && actions!.isNotEmpty)
                    Row(mainAxisSize: MainAxisSize.min, children: actions!)
                  else if (leading != null && balanceLeading)
                    const SizedBox(width: 44 + Spacing.inputPadding)
                  else
                    const SizedBox(width: Spacing.inputPadding),
                ],
              ),
            ),
            ?bottom,
          ],
        ),
      ),
    );

    if (overlayStyle != null) {
      bar = AnnotatedRegion<SystemUiOverlayStyle>(
        value: overlayStyle,
        child: bar,
      );
    }

    return bar;
  }
}

/// Helper to build a standard floating app bar title pill with text.
class FloatingAppBarTitle extends StatelessWidget {
  final String text;
  final IconData? icon;

  const FloatingAppBarTitle({super.key, required this.text, this.icon});

  @override
  Widget build(BuildContext context) {
    final conduitTheme = context.conduitTheme;

    return FloatingAppBarPill(
      child: SizedBox(
        height: TouchTarget.minimum,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  color: conduitTheme.textPrimary.withValues(alpha: 0.7),
                  size: IconSize.md,
                ),
                const SizedBox(width: Spacing.sm),
              ],
              Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.headlineSmallStyle.copyWith(
                  color: conduitTheme.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Focusable/tappable wrapper for floating app bar pills.
class FloatingAppBarButton extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final bool isCircular;
  final String? semanticLabel;

  const FloatingAppBarButton({
    super.key,
    required this.child,
    this.onTap,
    this.isCircular = false,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final pill = FloatingAppBarPill(isCircular: isCircular, child: child);
    if (onTap == null) {
      return pill;
    }

    return Semantics(
      button: true,
      enabled: true,
      label: semanticLabel,
      child: Shortcuts(
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        child: AdaptiveFocusTarget(
          onActivate: onTap!,
          mouseCursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            // Its name stands for what it shows.
            child: ExcludeSemantics(
              excluding: semanticLabel != null,
              child: pill,
            ),
          ),
        ),
      ),
    );
  }
}

/// Helper to build a floating app bar icon button (circular pill with icon).
class FloatingAppBarIconButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onTap;
  final Color? iconColor;
  final String? semanticLabel;

  const FloatingAppBarIconButton({
    super.key,
    required this.icon,
    this.onTap,
    this.iconColor,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final conduitTheme = context.conduitTheme;

    return FloatingAppBarButton(
      onTap: onTap,
      isCircular: true,
      semanticLabel: semanticLabel,
      child: Icon(
        icon,
        color: iconColor ?? conduitTheme.textPrimary,
        size: IconSize.appBar,
      ),
    );
  }
}

/// Helper to build a floating app bar action with padding.
class FloatingAppBarAction extends StatelessWidget {
  final Widget child;

  const FloatingAppBarAction({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: Spacing.inputPadding),
      child: Center(child: child),
    );
  }
}

/// A search field on a glass pill.
///
/// On iOS 26 and later it is the system search bar
/// ([AdaptiveNativeSearchBar]) unless [nativeOnIOS26] is false. Like the
/// Flutter field, it takes text set in [controller] and focus requested
/// through [focusNode], and a list that hides the keyboard when it is
/// dragged hides its keyboard too.
class ConduitGlassSearchField extends StatelessWidget {
  const ConduitGlassSearchField({
    super.key,
    required this.controller,
    required this.hintText,
    required this.onChanged,
    required this.query,
    required this.onClear,
    this.focusNode,
    this.nativeOnIOS26 = true,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final String hintText;
  final ValueChanged<String> onChanged;
  final String query;

  /// Called by the clear button of the Material field. The iOS fields report
  /// clearing through [onChanged], with the empty text.
  final VoidCallback onClear;

  /// Whether iOS 26 and later may use the system search bar.
  final bool nativeOnIOS26;

  /// How high the field is: as its words need it at a large text size. In a bar,
  /// which can't grow with it, clamp the text size with
  /// [barMaxTextScaleFactor].
  static double heightOf(BuildContext context) {
    final style = AppTypography.standard;
    final line =
        MediaQuery.textScalerOf(context).scale(style.fontSize!) * style.height!;
    return math.max(TouchTarget.minimum, line + 2 * Spacing.sm);
  }

  /// The largest text whose words [TouchTarget.minimum] holds.
  static const barMaxTextScaleFactor = 1.3;

  @override
  Widget build(BuildContext context) {
    if (nativeOnIOS26 && PlatformUiCapabilities.usesNativeIOS26) {
      return AdaptiveNativeSearchBar(
        controller: controller,
        focusNode: focusNode,
        placeholder: hintText,
        onChanged: onChanged,
        height: heightOf(context),
      );
    }
    return _buildFlutterField(context);
  }

  Widget _buildFlutterField(BuildContext context) {
    final textColor = context.conduitTheme.textPrimary;
    final hintColor = context.conduitTheme.iconSecondary;

    final Widget searchField;

    if (PlatformInfo.isIOS) {
      // Keep the cursor on the iOS system tint instead of inheriting a
      // low-contrast custom theme color.
      searchField = CupertinoTheme(
        data: const CupertinoThemeData(
          primaryColor: CupertinoColors.activeBlue,
        ),
        child: CupertinoSearchTextField(
          controller: controller,
          focusNode: focusNode,
          onChanged: onChanged,
          placeholder: hintText,
          style: AppTypography.standard.copyWith(color: textColor),
          placeholderStyle: AppTypography.standard.copyWith(
            color: hintColor.withValues(alpha: 0.5),
          ),
          prefixIcon: Icon(CupertinoIcons.search, color: hintColor, size: 16),
          // Equal left/right insets so icon and clear button are balanced.
          prefixInsets: const EdgeInsetsDirectional.fromSTEB(14, 0, 9, 0),
          suffixInsets: const EdgeInsetsDirectional.fromSTEB(0, 0, 10, 0),
          suffixIcon: Icon(
            CupertinoIcons.xmark_circle_fill,
            semanticLabel: MaterialLocalizations.of(context).clearButtonTooltip,
          ),
          suffixMode: OverlayVisibilityMode.editing,
          itemColor: hintColor,
          // Small bottom offset nudges text up to align with the prefix icon.
          padding: const EdgeInsetsDirectional.fromSTEB(0, 0, 5, 2),
          decoration: const BoxDecoration(color: Colors.transparent),
        ),
      );
    } else {
      final placeholderColor = context.conduitTheme.inputPlaceholder;
      final clearIcon = Icon(Icons.clear, color: hintColor, size: 18);
      searchField = TextField(
        controller: controller,
        focusNode: focusNode,
        onChanged: onChanged,
        textAlignVertical: TextAlignVertical.center,
        magnifierConfiguration: nativeIosTextMagnifierConfiguration,
        style: AppTypography.standard.copyWith(color: textColor),
        decoration: InputDecoration(
          isDense: true,
          hintText: hintText,
          hintStyle: AppTypography.inputHintStyle.copyWith(
            color: placeholderColor,
          ),
          prefixIcon: Icon(Icons.search, color: hintColor, size: 18),
          prefixIconConstraints: const BoxConstraints(
            minWidth: TouchTarget.minimum,
            minHeight: TouchTarget.minimum,
          ),
          suffixIcon: query.isNotEmpty
              ? IconButton(
                  onPressed: onClear,
                  tooltip: MaterialLocalizations.of(context).clearButtonTooltip,
                  icon: clearIcon,
                )
              : null,
          suffixIconConstraints: const BoxConstraints(
            minWidth: TouchTarget.minimum,
            minHeight: TouchTarget.minimum,
          ),
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          // The words are centred; more than this would cut large ones.
          contentPadding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
        ),
      );
    }

    return SizedBox(
      height: heightOf(context),
      child: FloatingAppBarPill(child: searchField),
    );
  }
}

// =============================================================================
// EXISTING COMPONENTS
// =============================================================================

class ConduitButton extends StatelessWidget {
  final String text;
  final VoidCallback? onPressed;
  final bool isLoading;
  final bool isDestructive;
  final bool isSecondary;
  final IconData? icon;
  final double? width;
  final bool isFullWidth;
  final bool isCompact;
  final bool useNative;

  const ConduitButton({
    super.key,
    required this.text,
    this.onPressed,
    this.isLoading = false,
    this.isDestructive = false,
    this.isSecondary = false,
    this.icon,
    this.width,
    this.isFullWidth = false,
    this.isCompact = false,
    this.useNative = true,
  });

  @override
  Widget build(BuildContext context) {
    final styles = context.conduitButtonStyles;
    final variant = isDestructive
        ? styles.destructive()
        : isSecondary
        ? styles.secondary()
        : styles.primary();
    final isEnabled = !isLoading && onPressed != null;
    final backgroundColor = variant.background;
    final nativeGlass =
        useNative && PlatformUiCapabilities.usesNativeIOS26 && isSecondary;
    // A glass button is not filled with the variant's color, so a
    // destructive one shows its label in that color instead of the light
    // text meant for a filled background.
    final textColor = nativeGlass && isDestructive
        ? backgroundColor
        : variant.foreground;
    final unfilled =
        nativeGlass || variant.adaptiveStyle == AdaptiveButtonStyle.bordered;
    final displayedBackgroundColor = isEnabled
        ? backgroundColor
        : context.conduitTheme.buttonDisabled;
    final displayedTextColor = isEnabled
        ? textColor
        // Without a fill, only its label says that the button is off.
        : unfilled && !isLoading
        ? context.conduitTheme.iconDisabled
        : context.conduitTheme.buttonDisabledText;
    final textStyle = AppTypography.standard.copyWith(
      fontWeight: FontWeight.w600,
      color: displayedTextColor,
    );
    final minWidth = width ?? _contentMinWidth(context, textStyle);
    final nativeSymbol = icon == null ? null : conduitSfSymbolForIcon(icon!);

    // Build semantic label
    String semanticLabel = text;
    if (isLoading) {
      final l10n = AppLocalizations.of(context);
      semanticLabel = '${l10n?.loadingContent ?? 'Loading'}: $text';
    } else if (isDestructive) {
      final l10n = AppLocalizations.of(context);
      semanticLabel = '${l10n?.alertWarning ?? 'Warning'}: $text';
    }

    return Semantics(
      label: semanticLabel,
      button: true,
      enabled: isEnabled,
      onTap: isEnabled ? onPressed : null,
      child: GestureDetector(
        // The button above is what a screen reader presses.
        excludeFromSemantics: true,
        // Trigger haptic feedback on tap down for immediate tactile response
        onTapDown: (onPressed != null && !isLoading)
            ? (_) {
                ConduitHaptics.trigger(
                  isDestructive ? HapticType.warning : HapticType.light,
                );
              }
            : null,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final effectiveMinWidth =
                isFullWidth && constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : minWidth;

            final (:height, :radius, :padding, :severalLines) = _measureButton(
              context,
              this,
              maxWidth: width ?? constraints.maxWidth,
            );

            final glass = useNative && PlatformUiCapabilities.usesNativeIOS26;
            // The system's own button has one line, and cuts more words.
            final byLabel = glass
                ? !severalLines &&
                      (icon == null || !isLoading && nativeSymbol != null)
                : icon == null;

            final button = SizedBox(
              width: isFullWidth ? double.infinity : width,
              height: height,
              child: byLabel
                  ? AdaptiveButton(
                      onPressed: isEnabled ? onPressed : null,
                      label: _shownText,
                      sfSymbol: nativeSymbol == null
                          ? null
                          : SFSymbol(
                              nativeSymbol,
                              size: IconSize.small,
                              color: displayedTextColor,
                            ),
                      enabled: isEnabled,
                      color: displayedBackgroundColor,
                      textColor: displayedTextColor,
                      labelStyle: textStyle,
                      style: glass
                          ? isSecondary
                                ? AdaptiveButtonStyle.glass
                                : AdaptiveButtonStyle.prominentGlass
                          : variant.adaptiveStyle,
                      size: isCompact
                          ? AdaptiveButtonSize.small
                          : AdaptiveButtonSize.medium,
                      padding: padding,
                      borderRadius: BorderRadius.circular(radius),
                      minSize: Size(effectiveMinWidth, height),
                      useNative: useNative,
                    )
                  : AdaptiveButton.child(
                      onPressed: onPressed,
                      enabled: !isLoading && onPressed != null,
                      color: displayedBackgroundColor,
                      style: glass
                          ? isSecondary
                                ? AdaptiveButtonStyle.glass
                                : AdaptiveButtonStyle.prominentGlass
                          : variant.adaptiveStyle,
                      size: isCompact
                          ? AdaptiveButtonSize.small
                          : AdaptiveButtonSize.medium,
                      padding: padding,
                      borderRadius: BorderRadius.circular(radius),
                      minSize: Size(effectiveMinWidth, height),
                      useNative: useNative,
                      child: isLoading && icon != null
                          ? Semantics(
                              label:
                                  AppLocalizations.of(context)
                                      ?.loadingContent ??
                                  'Loading',
                              excludeSemantics: true,
                              child: SizedBox(
                                width: IconSize.small,
                                height: IconSize.small,
                                child: AdaptiveProgressIndicator(
                                  strokeWidth: 2,
                                  color: displayedTextColor,
                                ),
                              ),
                            )
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                if (icon != null) ...[
                                  Icon(
                                    icon,
                                    size: IconSize.small,
                                    color: displayedTextColor,
                                  ),
                                  SizedBox(width: Spacing.iconSpacing),
                                ],
                                Flexible(
                                  child:
                                      EnhancedAccessibilityService.createAccessibleText(
                                        _shownText,
                                        style: textStyle,
                                        maxLines: severalLines ? null : 1,
                                      ),
                                ),
                              ],
                            ),
                    ),
            );
            return ExcludeSemantics(child: button);
          },
        ),
      ),
    );
  }

  /// A label that already reads as in progress ("Stopping…") keeps its one
  /// ellipsis.
  String get _shownText => isLoading && !text.endsWith('…') ? '$text…' : text;

  double _contentMinWidth(BuildContext context, TextStyle textStyle) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: textStyle),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final iconWidth = icon == null ? 0 : IconSize.small + Spacing.iconSpacing;
    final horizontalPadding = isCompact ? Spacing.md : Spacing.buttonPadding;
    final minWidth = math.max(
      TouchTarget.minimum,
      painter.width + iconWidth + horizontalPadding * 2,
    );
    painter.dispose();
    return minWidth;
  }
}

/// Variants that map to [ConduitInputStyles] presets.
enum _InputVariant { standard, borderless, underline, compact }

/// A themed text input that delegates decoration to
/// [ConduitInputStyles].
///
/// Use the default constructor for standard form fields, or the
/// named constructors [ConduitInput.borderless],
/// [ConduitInput.underline], and [ConduitInput.compact] for
/// alternative styles.
class ConduitInput extends StatelessWidget {
  /// Label displayed above the input field.
  final String? label;

  /// Hint text shown inside the input when empty.
  final String? hint;

  /// Controller for the underlying text field.
  final TextEditingController? controller;

  /// Called when the text value changes.
  final ValueChanged<String>? onChanged;

  /// Called when the input is tapped.
  final VoidCallback? onTap;

  /// Whether the text is obscured (for passwords).
  final bool obscureText;

  /// Whether the input is interactive.
  final bool enabled;

  /// Whether the input should allow focus and selection but not editing.
  final bool readOnly;

  /// Error message shown below the input.
  final String? errorText;

  /// Maximum number of lines for the input.
  final int? maxLines;

  /// Minimum number of lines for multi-line inputs.
  final int? minLines;

  /// Widget displayed after the input text.
  final Widget? suffixIcon;

  /// Widget displayed before the input text.
  final Widget? prefixIcon;

  /// Keyboard type for the input.
  final TextInputType? keyboardType;

  /// Whether the input should autofocus on mount.
  final bool autofocus;

  /// Accessibility label for screen readers.
  final String? semanticLabel;

  /// Called when the user submits the input.
  final ValueChanged<String>? onSubmitted;

  /// Keyboard action requested for the input.
  final TextInputAction? textInputAction;

  /// Whether to display a required asterisk next to the label.
  final bool isRequired;

  /// Optional custom text style for the input content.
  final TextStyle? style;

  final _InputVariant _variant;

  /// Standard form input with outlined border and fill.
  const ConduitInput({
    super.key,
    this.label,
    this.hint,
    this.controller,
    this.onChanged,
    this.onTap,
    this.obscureText = false,
    this.enabled = true,
    this.readOnly = false,
    this.errorText,
    this.maxLines = 1,
    this.minLines,
    this.suffixIcon,
    this.prefixIcon,
    this.keyboardType,
    this.autofocus = false,
    this.semanticLabel,
    this.onSubmitted,
    this.textInputAction,
    this.isRequired = false,
    this.style,
  }) : _variant = _InputVariant.standard;

  /// Borderless input for chat, note editor, and inline edits.
  const ConduitInput.borderless({
    super.key,
    this.label,
    this.hint,
    this.controller,
    this.onChanged,
    this.onTap,
    this.obscureText = false,
    this.enabled = true,
    this.readOnly = false,
    this.errorText,
    this.maxLines = 1,
    this.minLines,
    this.suffixIcon,
    this.prefixIcon,
    this.keyboardType,
    this.autofocus = false,
    this.semanticLabel,
    this.onSubmitted,
    this.textInputAction,
    this.isRequired = false,
    this.style,
  }) : _variant = _InputVariant.borderless;

  /// Underline input for dialog text fields.
  const ConduitInput.underline({
    super.key,
    this.label,
    this.hint,
    this.controller,
    this.onChanged,
    this.onTap,
    this.obscureText = false,
    this.enabled = true,
    this.readOnly = false,
    this.errorText,
    this.maxLines = 1,
    this.minLines,
    this.suffixIcon,
    this.prefixIcon,
    this.keyboardType,
    this.autofocus = false,
    this.semanticLabel,
    this.onSubmitted,
    this.textInputAction,
    this.isRequired = false,
    this.style,
  }) : _variant = _InputVariant.underline;

  /// Compact input with tighter padding for search bars.
  const ConduitInput.compact({
    super.key,
    this.label,
    this.hint,
    this.controller,
    this.onChanged,
    this.onTap,
    this.obscureText = false,
    this.enabled = true,
    this.readOnly = false,
    this.errorText,
    this.maxLines = 1,
    this.minLines,
    this.suffixIcon,
    this.prefixIcon,
    this.keyboardType,
    this.autofocus = false,
    this.semanticLabel,
    this.onSubmitted,
    this.textInputAction,
    this.isRequired = false,
    this.style,
  }) : _variant = _InputVariant.compact;

  InputDecoration _resolveDecoration(ConduitInputStyles inputStyles) {
    final base = switch (_variant) {
      _InputVariant.standard => inputStyles.standard(
        hint: hint,
        error: errorText,
      ),
      _InputVariant.borderless => inputStyles.borderless(hint: hint),
      _InputVariant.underline => inputStyles.underline(hint: hint),
      _InputVariant.compact => inputStyles.compact(
        hint: hint,
        error: errorText,
      ),
    };

    return base.copyWith(
      suffixIcon: suffixIcon,
      prefixIcon: prefixIcon,
      errorText: switch (_variant) {
        _InputVariant.borderless || _InputVariant.underline => errorText,
        _ => null,
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final inputStyles = context.conduitInputStyles;
    final decoration = _resolveDecoration(inputStyles);
    final textStyle =
        style ??
        AppTypography.standard.copyWith(
          color: context.conduitTheme.textPrimary,
        );
    // A hint is cut at the end of the field's one line.
    final wraps =
        hint != null &&
        maxLines == 1 &&
        !obscureText &&
        MediaQuery.textScalerOf(context).scale(1) > 1.3;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (label != null) ...[
          Row(
            children: [
              Flexible(
                child: Text(
                  label!,
                  style: AppTypography.standard.copyWith(
                    fontWeight: FontWeight.w500,
                    color: context.conduitTheme.textPrimary,
                  ),
                ),
              ),
              if (isRequired) ...[
                SizedBox(width: Spacing.textSpacing),
                Text(
                  '*',
                  style: AppTypography.standard.copyWith(
                    color: context.conduitTheme.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
          SizedBox(height: Spacing.sm),
        ],
        Semantics(
          label:
              semanticLabel ??
              label ??
              (AppLocalizations.of(context)?.inputField ?? 'Input field'),
          textField: true,
          child: AdaptiveTextField(
            controller: controller,
            onChanged: onChanged,
            onTap: onTap,
            onSubmitted: onSubmitted,
            obscureText: obscureText,
            enabled: enabled,
            readOnly: readOnly,
            // The longest hint, Stop's in Chat Settings, takes five.
            maxLines: wraps ? 6 : maxLines,
            minLines: wraps ? 1 : minLines,
            // Still one line of text: Return ends it.
            keyboardType: wraps
                ? keyboardType ?? TextInputType.text
                : keyboardType,
            inputFormatters: wraps
                ? [FilteringTextInputFormatter.singleLineFormatter]
                : null,
            textInputAction: textInputAction,
            autofocus: autofocus,
            style: textStyle,
            placeholder: hint,
            suffixIcon: suffixIcon,
            prefixIcon: prefixIcon,
            decoration: wraps
                ? decoration.copyWith(maintainHintSize: false)
                : decoration,
          ),
        ),
      ],
    );
  }
}

class ConduitCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final VoidCallback? onTap;
  final bool isSelected;
  final bool isElevated;
  final bool isCompact;
  final Color? backgroundColor;
  final Color? borderColor;

  const ConduitCard({
    super.key,
    required this.child,
    this.padding,
    this.onTap,
    this.isSelected = false,
    this.isElevated = false,
    this.isCompact = false,
    this.backgroundColor,
    this.borderColor,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding:
            padding ??
            EdgeInsets.all(isCompact ? Spacing.md : Spacing.cardPadding),
        decoration: BoxDecoration(
          color: isSelected
              ? context.conduitTheme.buttonPrimary.withValues(
                  alpha: Alpha.highlight,
                )
              : backgroundColor ?? context.conduitTheme.cardBackground,
          borderRadius: BorderRadius.circular(AppBorderRadius.card),
          border: Border.all(
            color: isSelected
                ? context.conduitTheme.buttonPrimary.withValues(
                    alpha: Alpha.standard,
                  )
                : borderColor ?? context.conduitTheme.cardBorder,
            width: BorderWidth.standard,
          ),
          boxShadow: isElevated ? ConduitShadows.card(context) : null,
        ),
        child: child,
      ),
    );
  }
}

class ConduitIconButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;

  /// Whether it is drawn in the primary color. A look, not a state: a screen
  /// reader isn't told.
  final bool isActive;
  final Color? backgroundColor;
  final Color? iconColor;
  final bool isCompact;
  final bool isCircular;

  /// Uses system glass for controls floating over full-screen iOS media: the
  /// clear variant, which lets the photo or video through.
  final bool useGlass;

  const ConduitIconButton({
    super.key,
    required this.icon,
    this.onPressed,
    this.tooltip,
    this.isActive = false,
    this.backgroundColor,
    this.iconColor,
    this.isCompact = false,
    this.isCircular = true,
    this.useGlass = false,
  });

  @override
  Widget build(BuildContext context) {
    final styles = context.conduitButtonStyles;
    final variant = isActive ? styles.primary() : styles.ghost();
    final effectiveIconColor = onPressed == null
        ? context.conduitTheme.iconDisabled
        : iconColor ??
              (isActive
                  ? context.conduitTheme.accentTextOnTint
                  : context.conduitTheme.iconSecondary);
    final effectiveBackgroundColor =
        backgroundColor ??
        (isActive
            ? variant.background.withValues(alpha: Alpha.highlight)
            : Colors.transparent);

    final double size = isCompact
        ? TouchTarget.minimum
        : TouchTarget.comfortable;
    final borderRadius = BorderRadius.circular(
      isCircular ? AppBorderRadius.circular : AppBorderRadius.standard,
    );

    final useNativeGlass = PlatformUiCapabilities.usesNativeIOS26 && useGlass;
    final button = SizedBox.square(
      dimension: size,
      child: AdaptiveTooltip(
        message: tooltip ?? '',
        excludeFromSemantics: true,
        child: useNativeGlass
            ? AdaptiveButton.icon(
                onPressed: onPressed != null
                    ? () {
                        ConduitHaptics.selectionClick();
                        onPressed!();
                      }
                    : null,
                icon: icon,
                iconSize: isCompact ? IconSize.small : IconSize.medium,
                iconColor: effectiveIconColor,
                semanticLabel: tooltip,
                style: AdaptiveButtonStyle.clearGlass,
                minSize: Size.square(size),
                padding: EdgeInsets.zero,
                useSmoothRectangleBorder: !isCircular,
              )
            : AdaptiveButton.child(
                onPressed: onPressed != null
                    ? () {
                        ConduitHaptics.selectionClick();
                        onPressed!();
                      }
                    : null,
                enabled: onPressed != null,
                color: effectiveBackgroundColor,
                style: variant.adaptiveStyle,
                borderRadius: borderRadius,
                minSize: Size(size, size),
                padding: EdgeInsets.zero,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: borderRadius,
                    border: isActive
                        ? Border.all(
                            color: context.conduitTheme.buttonPrimary
                                .withValues(alpha: Alpha.standard),
                            width: BorderWidth.standard,
                          )
                        : null,
                  ),
                  child: SizedBox(
                    width: size,
                    height: size,
                    child: Center(
                      child: Icon(
                        icon,
                        size: isCompact ? IconSize.small : IconSize.medium,
                        color: effectiveIconColor,
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
    return useNativeGlass
        ? button
        // Merged: the button inside tells its focus.
        : MergeSemantics(
            child: Semantics(
              label: tooltip,
              button: true,
              enabled: onPressed != null,
              excludeSemantics: onPressed == null,
              child: button,
            ),
          );
  }
}

/// A text button for dialog actions, replacing raw [TextButton].
///
/// Wraps [AdaptiveButton] with [ConduitButtonStyles.ghost] for the
/// default style or uses primary/destructive colors for emphasis.
class ConduitTextButton extends StatelessWidget {
  /// The button label text.
  final String text;

  /// Called when the button is tapped.
  final VoidCallback? onPressed;

  /// Whether to use destructive (error) coloring.
  final bool isDestructive;

  /// Whether to use primary coloring for emphasis.
  final bool isPrimary;

  /// Creates a text button styled for dialog actions.
  const ConduitTextButton({
    super.key,
    required this.text,
    this.onPressed,
    this.isDestructive = false,
    this.isPrimary = false,
  });

  @override
  Widget build(BuildContext context) {
    final styles = context.conduitButtonStyles;
    final Color textColor;
    if (onPressed == null) {
      textColor = context.conduitTheme.iconDisabled;
    } else if (isDestructive) {
      textColor = styles.destructive().background;
    } else if (isPrimary) {
      textColor = context.conduitTheme.accentText;
    } else {
      textColor = styles.ghost().foreground;
    }

    return AdaptiveButton(
      onPressed: onPressed != null
          ? () {
              ConduitHaptics.trigger(
                isDestructive ? HapticType.warning : HapticType.light,
              );
              onPressed!();
            }
          : null,
      enabled: onPressed != null,
      label: text,
      style: AdaptiveButtonStyle.plain,
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      textColor: textColor,
      labelStyle: AppTypography.standard.copyWith(
        color: textColor,
        fontWeight: isPrimary || isDestructive
            ? FontWeight.w600
            : FontWeight.normal,
      ),
    );
  }
}

class ConduitLoadingIndicator extends StatelessWidget {
  final String? message;
  final double size;
  final bool isCompact;

  const ConduitLoadingIndicator({
    super.key,
    this.message,
    this.size = 24,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: size,
          height: size,
          child: context.usesCupertinoChrome
              ? CupertinoActivityIndicator(radius: size / 2)
              : CircularProgressIndicator(
                  strokeWidth: isCompact ? 2 : 3,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    context.conduitTheme.accentGraphic,
                  ),
                ),
        ),
        if (message != null) ...[
          SizedBox(height: isCompact ? Spacing.sm : Spacing.md),
          Text(
            message!,
            style: AppTypography.standard.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }
}

class ConduitEmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;
  final Widget? action;
  final bool isCompact;

  const ConduitEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: EdgeInsets.all(isCompact ? Spacing.md : Spacing.lg),
        child: SingleChildScrollView(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: isCompact ? IconSize.xxl : IconSize.xxl + Spacing.md,
                height: isCompact ? IconSize.xxl : IconSize.xxl + Spacing.md,
                decoration: BoxDecoration(
                  color: context.conduitTheme.surfaceBackground,
                  borderRadius: BorderRadius.circular(AppBorderRadius.circular),
                ),
                child: Icon(
                  icon,
                  size: isCompact ? IconSize.xl : TouchTarget.minimum,
                  color: context.conduitTheme.iconSecondary,
                ),
              ),
              SizedBox(height: isCompact ? Spacing.sm : Spacing.md),
              Text(
                title,
                style: AppTypography.headlineSmallStyle.copyWith(
                  color: context.conduitTheme.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
              if (message.isNotEmpty) ...[
                const SizedBox(height: Spacing.sm),
                Text(
                  message,
                  style: AppTypography.standard.copyWith(
                    color: context.conduitTheme.textSecondary,
                  ),
                  textAlign: TextAlign.center,
                  maxLines: isCompact ? 2 : null,
                  overflow: isCompact ? TextOverflow.ellipsis : null,
                ),
              ],
              if (action != null) ...[
                SizedBox(height: isCompact ? Spacing.md : Spacing.lg),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class ConduitBadge extends StatelessWidget {
  final String text;
  final Color? backgroundColor;
  final Color? textColor;
  final bool isCompact;
  // Optional text behavior controls for truncation/wrapping
  final int? maxLines;
  final TextOverflow? overflow;
  final bool? softWrap;

  const ConduitBadge({
    super.key,
    required this.text,
    this.backgroundColor,
    this.textColor,
    this.isCompact = false,
    this.maxLines,
    this.overflow,
    this.softWrap,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: isCompact ? Spacing.sm : Spacing.md,
        vertical: isCompact ? Spacing.xs : Spacing.sm,
      ),
      decoration: BoxDecoration(
        color:
            backgroundColor ??
            context.conduitTheme.buttonPrimary.withValues(
              alpha: Alpha.badgeBackground,
            ),
        borderRadius: BorderRadius.circular(AppBorderRadius.badge),
      ),
      child: Text(
        text,
        style: AppTypography.small.copyWith(
          color: textColor ?? context.conduitTheme.accentTextOnTint,
          fontWeight: FontWeight.w600,
        ),
        maxLines: maxLines,
        overflow: overflow,
        softWrap: softWrap,
      ),
    );
  }
}

class ConduitChip extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  final bool isSelected;
  final IconData? icon;
  final bool isCompact;

  const ConduitChip({
    super.key,
    required this.label,
    this.onTap,
    this.isSelected = false,
    this.icon,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    final chip = Container(
      padding: EdgeInsets.symmetric(
        horizontal: isCompact ? Spacing.sm : Spacing.md,
        vertical: isCompact ? Spacing.xs : Spacing.sm,
      ),
      decoration: BoxDecoration(
        color: isSelected
            ? context.conduitTheme.buttonPrimary.withValues(
                alpha: Alpha.highlight,
              )
            : context.conduitTheme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.chip),
        border: Border.all(
          color: isSelected
              ? context.conduitTheme.buttonPrimary.withValues(
                  alpha: Alpha.standard,
                )
              : context.conduitTheme.cardBorder,
          width: BorderWidth.standard,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(
              icon,
              size: isCompact ? IconSize.xs : IconSize.small,
              color: isSelected
                  ? context.conduitTheme.accentTextOnTint
                  : context.conduitTheme.iconSecondary,
            ),
            SizedBox(width: Spacing.iconSpacing),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.small.copyWith(
                color: isSelected
                    ? context.conduitTheme.accentTextOnTint
                    : context.conduitTheme.textSecondary,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
    // The pill keeps its height; the area that takes the tap grows to the
    // minimum touch target around it. The passthrough fit hands the chip the
    // same width constraints as before, so a chip filling an Expanded still
    // fills it and one in a Wrap still hugs its label.
    return Semantics(
      container: true,
      button: true,
      selected: isSelected,
      enabled: onTap != null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Stack(
          alignment: Alignment.center,
          fit: StackFit.passthrough,
          children: [
            const SizedBox(height: TouchTarget.minimum),
            chip,
          ],
        ),
      ),
    );
  }
}

class ConduitDivider extends StatelessWidget {
  final bool isCompact;
  final Color? color;

  const ConduitDivider({super.key, this.isCompact = false, this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: BorderWidth.standard,
      color: color ?? context.conduitTheme.dividerColor,
      margin: EdgeInsets.symmetric(
        vertical: isCompact ? Spacing.sm : Spacing.md,
      ),
    );
  }
}

class ConduitSpacer extends StatelessWidget {
  final double height;
  final bool isCompact;

  const ConduitSpacer({super.key, this.height = 16, this.isCompact = false});

  @override
  Widget build(BuildContext context) {
    return SizedBox(height: isCompact ? height * 0.5 : height);
  }
}

/// Enhanced section header with better typography
class ConduitSectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? action;
  final bool isCompact;

  const ConduitSectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.action,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: isCompact ? Spacing.md : Spacing.pagePadding,
        vertical: isCompact ? Spacing.sm : Spacing.md,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: AppTypography.headlineSmallStyle.copyWith(
                    color: context.conduitTheme.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (subtitle != null) ...[
                  SizedBox(height: Spacing.textSpacing),
                  Text(
                    subtitle!,
                    style: AppTypography.standard.copyWith(
                      color: context.conduitTheme.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (action != null) ...[SizedBox(width: Spacing.md), action!],
        ],
      ),
    );
  }
}

/// Enhanced list item with better consistency
class ConduitListItem extends StatelessWidget {
  final Widget leading;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool isSelected;
  final bool isCompact;

  const ConduitListItem({
    super.key,
    required this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.isSelected = false,
    this.isCompact = false,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.all(
          isCompact ? Spacing.sm : Spacing.listItemPadding,
        ),
        decoration: BoxDecoration(
          color: isSelected
              ? context.conduitTheme.buttonPrimary.withValues(
                  alpha: Alpha.highlight,
                )
              : Colors.transparent,
          borderRadius: BorderRadius.circular(AppBorderRadius.standard),
        ),
        child: Row(
          children: [
            leading,
            SizedBox(width: isCompact ? Spacing.sm : Spacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  title,
                  if (subtitle != null) ...[
                    SizedBox(height: Spacing.textSpacing),
                    subtitle!,
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              SizedBox(width: isCompact ? Spacing.sm : Spacing.md),
              trailing!,
            ],
          ],
        ),
      ),
    );
  }
}
