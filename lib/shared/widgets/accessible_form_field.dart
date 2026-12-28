part of 'conduit_components.dart';

/// Enhanced form field with better accessibility and validation
class AccessibleFormField extends StatelessWidget {
  final String? label;

  /// Off where a heading right above the field says [label] already: the field
  /// takes the whole width, and [label] stays its name for a screen reader.
  final bool showLabel;
  final String? hint;
  final TextEditingController? controller;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onTap;
  final bool obscureText;
  final bool enabled;
  final bool readOnly;
  final String? errorText;
  final int? maxLines;
  final int? minLines;
  final Widget? suffixIcon;
  final Widget? prefixIcon;
  final TextInputType? keyboardType;
  final bool autofocus;
  final String? semanticLabel;
  final String? Function(String?)? validator;
  final bool isRequired;
  final bool isCompact;
  final Iterable<String>? autofillHints;
  final FocusNode? focusNode;
  final TextInputAction? textInputAction;
  final bool autocorrect;
  final TextStyle? style;
  final bool iosSettingsRow;

  /// Caps the iOS row label at `(iosLabelFlex + 1) / 10` of the row width;
  /// the value field always keeps a touch target's width.
  final int iosLabelFlex;

  const AccessibleFormField({
    super.key,
    this.label,
    this.showLabel = true,
    this.hint,
    this.controller,
    this.onChanged,
    this.onSubmitted,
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
    this.validator,
    this.isRequired = false,
    this.isCompact = false,
    this.autofillHints,
    this.focusNode,
    this.textInputAction,
    this.autocorrect = true,
    this.style,
    this.iosSettingsRow = false,
    this.iosLabelFlex = 4,
  }) : assert(iosLabelFlex > 0 && iosLabelFlex < 10);

  static const double _fieldRadius = AppBorderRadius.lg;

  static OutlineInputBorder _outline(
    Color color, {
    double width = BorderWidth.regular,
  }) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(_fieldRadius),
    borderSide: BorderSide(color: color, width: width),
  );

  @override
  Widget build(BuildContext context) {
    final hasExternalError = errorText?.trim().isNotEmpty ?? false;
    if (PlatformInfo.isIOS && iosSettingsRow && label != null) {
      return _buildIosSettingsRow(context, hasExternalError);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (label != null && showLabel) ...[
          _labelSemantics(
            context,
            child: Wrap(
              spacing: Spacing.textSpacing,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  label!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.standard.copyWith(
                    fontWeight: FontWeight.w500,
                    color: context.conduitTheme.textPrimary,
                  ),
                ),
                if (isRequired)
                  Text(
                    '*',
                    style: AppTypography.standard.copyWith(
                      color: context.conduitTheme.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
          ),
          SizedBox(height: isCompact ? Spacing.xs : Spacing.sm),
        ],
        Semantics(
          label: _spokenName(context),
          hint: _spokenHint,
          textField: true,
          isRequired: isRequired ? true : null,
          child: _buildInput(
            context,
            suffix: suffixIcon,
            inputStyle:
                style ??
                AppTypography.standard.copyWith(
                  color: context.conduitTheme.textPrimary,
                ),
            inputPadding: EdgeInsets.symmetric(
              horizontal: isCompact ? Spacing.md : Spacing.inputPadding,
              vertical: isCompact ? Spacing.sm : Spacing.md,
            ),
            materialDecoration: InputDecoration(
              hintText: hint,
              hintStyle: AppTypography.inputHintStyle.copyWith(
                color: context.conduitTheme.inputPlaceholder,
              ),
              // Outlined field: grouped-card fill that lifts off the
              // grouped settings page, a hairline outline, and a firmer ink
              // outline while focused.
              filled: true,
              fillColor: context.conduitTheme.groupedSurface,
              border: _outline(context.conduitTheme.inputBorder),
              enabledBorder: _outline(context.conduitTheme.inputBorder),
              focusedBorder: _outline(
                context.conduitTheme.textPrimary,
                width: BorderWidth.medium,
              ),
              errorBorder: _outline(context.conduitTheme.error),
              focusedErrorBorder: _outline(
                context.conduitTheme.error,
                width: BorderWidth.medium,
              ),
              contentPadding: EdgeInsets.symmetric(
                horizontal: isCompact ? Spacing.md : Spacing.inputPadding,
                vertical: isCompact ? Spacing.sm : Spacing.md,
              ),
              suffixIcon: suffixIcon,
              prefixIcon: prefixIcon,
              errorText: context.usesCupertinoChrome ? null : errorText,
              // Material cuts an error to one line unless told how many; no
              // translation gets near this many, even at the largest text.
              errorMaxLines: 20,
              errorStyle: AppTypography.small.copyWith(
                color: context.conduitTheme.error,
              ),
            ),
            cupertinoBoxDecoration: BoxDecoration(
              color: enabled
                  ? context.conduitTheme.groupedSurface
                  : context.conduitTheme.buttonDisabled,
              border: Border.all(
                color: hasExternalError
                    ? context.conduitTheme.error
                    : context.conduitTheme.inputBorder,
                width: BorderWidth.regular,
              ),
              borderRadius: BorderRadius.circular(_fieldRadius),
            ),
          ),
        ),
        if (context.usesCupertinoChrome && hasExternalError)
          Semantics(
            liveRegion: true,
            label: errorText,
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.only(
                  top: Spacing.xs,
                  left: Spacing.inputPadding,
                ),
                child: Text(
                  errorText!,
                  style: AppTypography.small.copyWith(
                    color: context.conduitTheme.error,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildIosSettingsRow(BuildContext context, bool hasExternalError) {
    final theme = context.conduitTheme;
    final labelStyle = AppTypography.bodyMediumStyle.copyWith(
      color: theme.textPrimary,
      fontWeight: FontWeight.w400,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: TouchTarget.comfortable),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
            // Like iOS Settings, the label keeps its natural width (capped so
            // a long label cannot starve the value) and the value takes the
            // rest; a fixed split truncated labels such as "Connection name".
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                children: [
                  if (showLabel) ...[
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: _iosSettingsRowLabelMaxWidth(
                          constraints.maxWidth,
                          iosLabelFlex: iosLabelFlex,
                        ),
                      ),
                      // In an iOS settings list, required fields are conveyed
                      // by validation and Save availability. Red asterisks make
                      // the row read like a web form and add visual noise.
                      child: ExcludeSemantics(
                        child: Text(
                          label!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: labelStyle,
                        ),
                      ),
                    ),
                    const SizedBox(width: Spacing.md),
                  ],
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: Semantics(
                            label: _spokenName(context),
                            hint: _spokenHint,
                            textField: true,
                            isRequired: isRequired ? true : null,
                            child: _buildInput(
                              context,
                              textAlign: showLabel
                                  ? TextAlign.end
                                  : TextAlign.start,
                              inputStyle:
                                  style ??
                                  AppTypography.bodyMediumStyle.copyWith(
                                    color: theme.textPrimary,
                                  ),
                              inputPadding: EdgeInsetsDirectional.only(
                                end: suffixIcon == null ? 0 : Spacing.sm,
                                top: Spacing.md,
                                bottom: Spacing.md,
                              ),
                              materialDecoration: const InputDecoration(
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                contentPadding: EdgeInsets.zero,
                              ),
                              cupertinoBoxDecoration: const BoxDecoration(
                                color: Colors.transparent,
                              ),
                            ),
                          ),
                        ),
                        if (suffixIcon != null)
                          SizedBox(
                            width: IconSize.small,
                            height: TouchTarget.minimum,
                            child: OverflowBox(
                              minWidth: TouchTarget.minimum,
                              maxWidth: TouchTarget.minimum,
                              minHeight: TouchTarget.minimum,
                              maxHeight: TouchTarget.minimum,
                              child: suffixIcon,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (hasExternalError)
          Semantics(
            liveRegion: true,
            label: errorText,
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.md,
                  0,
                  Spacing.md,
                  Spacing.sm,
                ),
                child: Text(
                  errorText!,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.error,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// The label above the field. The field is named by it, so it is no stop of
  /// its own, but where the system can't be told a field's name.
  Widget _labelSemantics(BuildContext context, {required Widget child}) {
    final hidden = ExcludeSemantics(child: child);
    if (PlatformUiCapabilities.namesTextFields) return hidden;
    return Semantics(
      container: true,
      label: _spokenName(context),
      hint: _spokenHint,
      child: hidden,
    );
  }

  /// The field's name for a screen reader: the one on the screen, which voice
  /// control goes by, with that it is required. Neither TalkBack nor VoiceOver
  /// is told [SemanticsProperties.isRequired], and a hint can be switched off
  /// in VoiceOver.
  String _spokenName(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final name = label ?? semanticLabel ?? l10n?.inputField ?? 'Input field';
    if (!isRequired) return name;
    return '$name, ${l10n?.requiredFieldHelper ?? 'Required field'}';
  }

  /// A [semanticLabel] that says more than the label on the screen.
  String? get _spokenHint =>
      label == null || semanticLabel == label ? null : semanticLabel;

  Widget _buildInput(
    BuildContext context, {
    required EdgeInsetsGeometry inputPadding,
    required InputDecoration materialDecoration,
    required BoxDecoration cupertinoBoxDecoration,
    required TextStyle inputStyle,
    TextAlign textAlign = TextAlign.start,
    Widget? suffix,
  }) {
    return AdaptiveTextFormField(
      controller: controller,
      focusNode: focusNode,
      onChanged: onChanged,
      onTap: onTap,
      onSubmitted: onSubmitted,
      obscureText: obscureText,
      enabled: enabled,
      readOnly: readOnly,
      maxLines: maxLines,
      minLines: minLines,
      keyboardType: keyboardType,
      textInputAction: textInputAction,
      autocorrect: autocorrect,
      autofocus: autofocus,
      validator: validator != null
          ? (value) => validator!(value ?? controller?.text)
          : null,
      autofillHints: autofillHints?.toList(),
      placeholder: hint,
      prefixIcon: prefixIcon,
      suffixIcon: suffix,
      textAlign: textAlign,
      style: inputStyle,
      padding: inputPadding,
      decoration: materialDecoration,
      cupertinoDecoration: cupertinoBoxDecoration,
    );
  }
}

/// Widest the label of an iOS settings-style form row may be: its
/// `iosLabelFlex` share, but always leaving the gap and a touch target's
/// width for the value field.
double _iosSettingsRowLabelMaxWidth(
  double rowWidth, {
  required int iosLabelFlex,
}) {
  final share = rowWidth * (iosLabelFlex + 1) / 10;
  final reserved = rowWidth - Spacing.md - TouchTarget.minimum;
  return share.clamp(0.0, reserved.clamp(0.0, double.infinity)).toDouble();
}
